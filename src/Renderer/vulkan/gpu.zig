const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../VulkanContext.zig").VulkanContext;
const Chunk = @import("../../world/Chunk.zig");
const meshlet = @import("../meshlet.zig");
const core = @import("core.zig");

pub const StagingRing = struct {
    const transfer_alignment: vk.DeviceSize = 256;

    allocator: std.mem.Allocator,

    mapping: []align(transfer_alignment) u8,

    head: vk.DeviceSize,
    entries: std.ArrayList(struct { ptr: [*]const u8, timeline_value: ?u64 }),
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, cpu_to_gpu_allocator: std.mem.Allocator, capacity_bytes: vk.DeviceSize) !StagingRing {
        const mapping = try cpu_to_gpu_allocator.alignedAlloc(u8, .fromByteUnits(transfer_alignment), capacity_bytes);
        errdefer cpu_to_gpu_allocator.free(mapping);

        return .{
            .allocator = allocator,
            .mapping = mapping,
            .head = 0,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *StagingRing, cpu_to_gpu_allocator: std.mem.Allocator) void {
        cpu_to_gpu_allocator.free(self.mapping);
        self.entries.deinit(self.allocator);
    }

    /// A staging slice, or null when the ring is full. An entry-allocation failure propagates.
    pub fn alloc(self: *StagingRing, io: std.Io, size: vk.DeviceSize) !?[]u8 {
        const result = try self.allocPair(io, .{ size, 0 });
        return if (result) |pair| pair[0] else null;
    }

    /// Reserves both sizes atomically (zero yields null), removing the unbound-slice FIFO hold-and-wait.
    pub fn allocPair(self: *StagingRing, io: std.Io, sizes: [2]vk.DeviceSize) !?[2]?[]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var total: vk.DeviceSize = 0;
        for (sizes) |size| total += std.mem.alignForward(vk.DeviceSize, size, transfer_alignment);
        // A pair too large for an empty ring would spin forever in the caller. Fail loudly.
        if (total > self.mapping.len) return error.StagingTooLarge;

        const wraps = self.head + total > self.mapping.len;
        if (self.entries.items.len > 0) {
            // FIFO retirement keeps entries[0] as the tail while any bytes are live.
            const tail_offset: vk.DeviceSize = @intCast(@intFromPtr(self.entries.items[0].ptr) - @intFromPtr(self.mapping.ptr));
            std.debug.assert(tail_offset <= self.mapping.len);
            // Never wrap into [0, tail), which still holds live bytes mid-transfer.
            const fits = if (self.head <= tail_offset) total <= tail_offset - self.head else !wraps or total <= tail_offset;
            if (!fits) return null;
        }

        var entry_count: usize = 0;
        for (sizes) |size| entry_count += @intFromBool(size != 0);
        try self.entries.ensureUnusedCapacity(self.allocator, entry_count);

        if (wraps) self.head = 0;

        var result: [2]?[]u8 = .{ null, null };
        for (sizes, &result) |size, *slot| {
            if (size == 0) continue;
            const slice = self.mapping[self.head..][0..@intCast(size)];
            self.entries.appendAssumeCapacity(.{ .ptr = slice.ptr, .timeline_value = null });
            self.head += std.mem.alignForward(vk.DeviceSize, size, transfer_alignment);
            slot.* = slice;
        }
        return result;
    }

    fn findEntryIndex(self: *StagingRing, slice: []const u8) ?usize {
        // bind and cancel target the newest slices, so scan from the tail.
        var i: usize = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (self.entries.items[i].ptr == slice.ptr) return i;
        }
        return null;
    }

    pub fn bind(self: *StagingRing, io: std.Io, slice: []const u8, timeline_value: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.findEntryIndex(slice)) |index| self.entries.items[index].timeline_value = timeline_value;
    }

    pub fn retire(self: *StagingRing, io: std.Io, current_transfer_val: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var retire_count: usize = 0;
        for (self.entries.items) |entry| {
            if ((entry.timeline_value orelse break) > current_transfer_val) break;
            retire_count += 1;
        }
        if (retire_count > 0) @memmove(self.entries.items[0 .. self.entries.items.len - retire_count], self.entries.items[retire_count..]);
        self.entries.items.len -= retire_count;
        if (self.entries.items.len == 0) self.head = 0;
    }

    pub fn cancel(self: *StagingRing, io: std.Io, slice: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self.findEntryIndex(slice) orelse return;
        std.debug.assert(self.entries.items[index].timeline_value == null);
        _ = self.entries.orderedRemove(index);
        if (index == self.entries.items.len) {
            // A cancelled newest entry retracts head so its space is reusable now.
            const aligned = std.mem.alignForward(vk.DeviceSize, slice.len, transfer_alignment);
            std.debug.assert(self.head >= aligned);
            self.head -= aligned;
        }
        if (self.entries.items.len == 0) self.head = 0;
    }
};

const log = std.log.scoped(.gpu_region_allocator);

const buf_align: std.mem.Alignment = .fromByteUnits(256);

const Region = struct {
    offset: vk.DeviceSize,
    length: vk.DeviceSize,
    /// Graphics timeline value by which every reader of this region completed. A reuse must wait for it.
    safe_graphics: u64,
};

pub const GpuRegionAllocator = struct {
    pub const AllocResult = struct {
        offset: vk.DeviceSize,
        buffer: vk.Buffer,
        buffer_offset: vk.DeviceSize,
        /// 0 for a fresh (never-read) region. The free-time graphics value for a reused one.
        safe_graphics: u64,
    };

    /// What the frame thread binds and barriers, read as one snapshot by `binding`.
    pub const Binding = struct { buffer: vk.Buffer, offset: vk.DeviceSize, used: vk.DeviceSize };

    buffer_slice: []align(buf_align.toByteUnits()) u8,
    // Atomics so the frame thread reads them lock-free. Grow brackets the swap with an odd/even binding_seq (seqlock).
    buffer: std.atomic.Value(vk.Buffer),
    buffer_offset: std.atomic.Value(vk.DeviceSize),
    used: std.atomic.Value(vk.DeviceSize) = .init(0),
    binding_seq: std.atomic.Value(u32) = .init(0),

    free_regions: std.ArrayList(Region) = .empty,
    free_list_allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,

    /// Takes ownership of `slice`, which `buffer` backs starting at `buffer_offset`.
    pub fn init(free_list_allocator: std.mem.Allocator, slice: []align(buf_align.toByteUnits()) u8, buffer: vk.Buffer, buffer_offset: vk.DeviceSize) GpuRegionAllocator {
        return .{
            .buffer_slice = slice,
            .buffer = .init(buffer),
            .buffer_offset = .init(buffer_offset),
            .free_list_allocator = free_list_allocator,
        };
    }

    pub fn deinit(self: *GpuRegionAllocator, gpu_allocator: std.mem.Allocator) void {
        self.free_regions.deinit(self.free_list_allocator);
        gpu_allocator.free(self.buffer_slice);
    }

    pub fn allocRegion(self: *GpuRegionAllocator, io: std.Io, length: vk.DeviceSize) ?AllocResult {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const buffer = self.buffer.load(.monotonic);
        const buffer_offset = self.buffer_offset.load(.monotonic);

        if (self.findFreeRegion(length)) |found| {
            return .{ .offset = found.offset, .buffer = buffer, .buffer_offset = buffer_offset, .safe_graphics = found.safe_graphics };
        }
        const current_used = self.used.load(.monotonic);
        const new_used, const overflow = @addWithOverflow(current_used, length);
        if (overflow != 0 or new_used > self.buffer_slice.len) return null;
        // Release pairs with `binding`: a reader seeing a grown size also sees the seq change.
        self.used.store(new_used, .release);
        return .{ .offset = current_used, .buffer = buffer, .buffer_offset = buffer_offset, .safe_graphics = 0 };
    }

    /// A consistent buffer, offset, and used size. Lock-free, retrying only while a grow swaps the buffer.
    pub fn binding(self: *const GpuRegionAllocator) Binding {
        while (true) {
            const seq = self.binding_seq.load(.acquire);
            const result: Binding = .{
                .buffer = self.buffer.load(.acquire),
                .offset = self.buffer_offset.load(.acquire),
                .used = self.used.load(.acquire),
            };
            if (seq % 2 == 0 and self.binding_seq.load(.monotonic) == seq) return result;
            std.atomic.spinLoopHint();
        }
    }

    fn overlaps(offset: vk.DeviceSize, length: vk.DeviceSize, region: Region) bool {
        return offset < region.offset + region.length and region.offset < offset + length;
    }

    fn findFreeRegion(self: *GpuRegionAllocator, length: vk.DeviceSize) ?struct { offset: vk.DeviceSize, safe_graphics: u64 } {
        // Best-fit: the smallest gap that fits, so small meshes stop stranding large ones.
        var best: ?usize = null;
        var best_len: vk.DeviceSize = std.math.maxInt(vk.DeviceSize);
        for (self.free_regions.items, 0..) |region, i| {
            if (region.length < length or region.length >= best_len) continue;
            best = i;
            // No smaller region can fit, so an exact match ends the scan.
            if (region.length == length) break;
            best_len = region.length;
        }
        const i = best orelse return null;
        const region = self.free_regions.items[i];
        if (region.length == length) {
            _ = self.free_regions.orderedRemove(i);
        } else {
            self.free_regions.items[i] = .{
                .offset = region.offset + length,
                .length = region.length - length,
                .safe_graphics = region.safe_graphics,
            };
        }
        return .{ .offset = region.offset, .safe_graphics = region.safe_graphics };
    }

    pub fn freeRegion(self: *GpuRegionAllocator, io: std.Io, offset: vk.DeviceSize, length: vk.DeviceSize, current_graphics_val: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        // Sorted by offset: the insert point is a binary search and only its neighbors overlap.
        const insertion_index = std.sort.lowerBound(Region, self.free_regions.items, offset, struct {
            fn order(context: vk.DeviceSize, region: Region) std.math.Order {
                return std.math.order(context, region.offset);
            }
        }.order);
        if ((insertion_index > 0 and overlaps(offset, length, self.free_regions.items[insertion_index - 1])) or
            (insertion_index < self.free_regions.items.len and overlaps(offset, length, self.free_regions.items[insertion_index])))
        {
            std.debug.panic("GpuRegionAllocator.freeRegion: overlapping free of [{d}, {d})", .{ offset, offset + length });
        }

        self.free_regions.insert(self.free_list_allocator, insertion_index, .{ .offset = offset, .length = length, .safe_graphics = current_graphics_val }) catch @panic("GpuRegionAllocator.freeRegion: insert OOM");

        // The list stays sorted and merged, so at most one neighbor touches each side.
        var merge_index = insertion_index;
        if (merge_index > 0 and mergeTouching(&self.free_regions, merge_index - 1)) merge_index -= 1;
        if (merge_index + 1 < self.free_regions.items.len) _ = mergeTouching(&self.free_regions, merge_index);
    }

    /// One region handed to `freeRegions`.
    pub const FreedRegion = struct {
        offset: vk.DeviceSize,
        length: vk.DeviceSize,
        safe_graphics: u64 = 0,
    };

    /// Frees many regions with one sorted merge instead of one insertion each. The list stays sorted and merged, but
    /// this is O((n + free list) log n) rather than O(n * free list).
    pub fn freeRegions(self: *GpuRegionAllocator, io: std.Io, regions: []FreedRegion) void {
        if (regions.len == 0) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        std.mem.sort(FreedRegion, regions, {}, struct {
            fn lessThan(_: void, a: FreedRegion, b: FreedRegion) bool {
                return a.offset < b.offset;
            }
        }.lessThan);

        var merged: std.ArrayList(Region) = .empty;
        merged.ensureTotalCapacity(self.free_list_allocator, self.free_regions.items.len + regions.len) catch @panic("GpuRegionAllocator.freeRegions: OOM");
        var old: usize = 0;
        var incoming: usize = 0;
        var current: ?Region = null;
        while (old < self.free_regions.items.len or incoming < regions.len) {
            const take_old = incoming >= regions.len or (old < self.free_regions.items.len and self.free_regions.items[old].offset <= regions[incoming].offset);
            const next: Region = if (take_old) self.free_regions.items[old] else .{
                .offset = regions[incoming].offset,
                .length = regions[incoming].length,
                .safe_graphics = regions[incoming].safe_graphics,
            };
            if (take_old) old += 1 else incoming += 1;
            if (current) |*region| {
                if (next.offset < region.offset + region.length) {
                    std.debug.panic("GpuRegionAllocator.freeRegions: overlapping free of [{d}, {d})", .{ next.offset, next.offset + next.length });
                }
                if (next.offset == region.offset + region.length) {
                    region.length += next.length;
                    region.safe_graphics = @max(region.safe_graphics, next.safe_graphics);
                    continue;
                }
                merged.appendAssumeCapacity(region.*);
            }
            current = next;
        }
        if (current) |region| merged.appendAssumeCapacity(region);
        self.free_regions.deinit(self.free_list_allocator);
        self.free_regions = merged;
    }

    /// Folds `regions.items[index + 1]` into `index` when it starts where `index` ends. The merged region keeps the later safe-graphics value.
    fn mergeTouching(regions: *std.ArrayList(Region), index: usize) bool {
        const left = &regions.items[index];
        const right = regions.items[index + 1];
        if (left.offset + left.length != right.offset) return false;
        left.safe_graphics = @max(left.safe_graphics, right.safe_graphics);
        left.length += right.length;
        _ = regions.orderedRemove(index + 1);
        return true;
    }

    /// The buffer size the next `grow` needs: 1.5 times the current one, rounded up to `buf_align`,
    /// which bounds both the unused tail and the old-plus-new peak while a grow copies.
    pub fn nextCapacity(self: *GpuRegionAllocator, io: std.Io) !vk.DeviceSize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const len = self.buffer_slice.len;
        return buf_align.forward(std.math.add(usize, len, len / 2) catch return error.OutOfMemory);
    }

    /// Swaps in `new_slice` and `buffer`, which the caller allocates outside the locks because device allocation is slow.
    /// Returns null when the new slice does not grow.
    pub fn grow(self: *GpuRegionAllocator, io: std.Io, new_slice: []align(buf_align.toByteUnits()) u8, buffer: vk.Buffer, buffer_offset: vk.DeviceSize) ?struct {
        old_slice: []align(buf_align.toByteUnits()) u8,
        old_buffer: vk.Buffer,
        old_buffer_offset: vk.DeviceSize,
        old_used: vk.DeviceSize,
    } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (new_slice.len <= self.buffer_slice.len) return null;
        log.info("growing from {d} MB to {d} MB", .{
            self.buffer_slice.len / (1024 * 1024),
            new_slice.len / (1024 * 1024),
        });

        const old_slice = self.buffer_slice;
        const old_buffer = self.buffer.load(.monotonic);
        const old_buffer_offset = self.buffer_offset.load(.monotonic);

        self.buffer_slice = new_slice;
        // Freed regions stay reusable: the caller copies [0, used), so their offsets hold.
        const seq = self.binding_seq.load(.monotonic);
        self.binding_seq.store(seq +% 1, .monotonic);
        self.buffer_offset.store(buffer_offset, .release);
        self.buffer.store(buffer, .release);
        self.binding_seq.store(seq +% 2, .release);

        log.info("grew to {d} MB", .{self.buffer_slice.len / (1024 * 1024)});

        return .{ .old_slice = old_slice, .old_buffer = old_buffer, .old_buffer_offset = old_buffer_offset, .old_used = self.used.load(.monotonic) };
    }
};

const reservoir_size = 512;

pub const CommandPoolReservoir = struct {
    pools: [reservoir_size]vk.CommandPool = undefined,
    cmds: [reservoir_size]vk.CommandBuffer = undefined,
    used: [reservoir_size]std.atomic.Value(bool) = @splat(std.atomic.Value(bool).init(false)),
    /// Number of created pools. Only `pools[0..count]` are valid.
    count: usize = 0,

    /// A pool, its command buffer, and their reservoir slot, which `returnPool` frees without a search.
    pub const Borrowed = struct { pool: vk.CommandPool, cmd: vk.CommandBuffer, index: usize };

    pub fn init(self: *CommandPoolReservoir, dev: DeviceProxy, queue_family: u32, vkalloc: *const vk.AllocationCallbacks) !void {
        errdefer self.deinit(dev, vkalloc);
        for (&self.pools, &self.cmds) |*pool, *cmd| {
            pool.* = try dev.createCommandPool(&.{ .flags = .{ .reset_command_buffer = true }, .queue_family_index = queue_family }, vkalloc);
            self.count += 1;
            try dev.allocateCommandBuffers(&.{ .command_pool = pool.*, .level = .primary, .command_buffer_count = 1 }, (&cmd.*)[0..1]);
        }
    }

    pub fn deinit(self: *CommandPoolReservoir, dev: DeviceProxy, vkalloc: *const vk.AllocationCallbacks) void {
        for (self.pools[0..self.count]) |pool| dev.destroyCommandPool(pool, vkalloc);
    }

    pub fn tryBorrowPool(self: *CommandPoolReservoir) ?Borrowed {
        for (self.pools[0..self.count], self.cmds[0..self.count], self.used[0..self.count], 0..) |pool, cmd, *is_used, index| {
            if (is_used.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                return .{ .pool = pool, .cmd = cmd, .index = index };
            }
        }
        return null;
    }

    pub fn returnPool(self: *CommandPoolReservoir, dev: DeviceProxy, borrowed: Borrowed) void {
        dev.resetCommandPool(borrowed.pool, .{}) catch {
            @panic("CommandPoolReservoir.returnPool: resetCommandPool failed - command pool is now unusable");
        };
        self.used[borrowed.index].store(false, .release);
    }
};

/// Shared GPU allocation pools: device-local and host-visible memory, each in a SafeAllocator.
pub const GpuMemory = struct {
    /// Distinct canaries, so a block freed through the wrong pool fails at the SafeAllocator layer.
    const gpu_only_canary: u32 = 0x4750555F;
    const cpu_to_gpu_canary: u32 = 0x4350555F;

    backing_allocator: core.VulkanBackingAllocator,
    gpu_only_gpa: std.heap.SafeAllocator = undefined,
    cpu_to_gpu_gpa: std.heap.SafeAllocator = undefined,

    pub fn init(self: *GpuMemory, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext) !void {
        self.backing_allocator = core.VulkanBackingAllocator.init(
            vk_ctx.dev,
            vk_ctx.mem_props,
            io,
            allocator,
            vk_ctx.queue_family_index,
            vk_ctx.transfer_queue_family_index,
            vk_ctx.vkalloc,
        );
        errdefer self.backing_allocator.deinit();

        self.gpu_only_gpa = .init(self.backing_allocator.allocator(.gpu_only), .{ .canary = gpu_only_canary });
        errdefer _ = self.gpu_only_gpa.deinit();

        self.cpu_to_gpu_gpa = .init(self.backing_allocator.allocator(.cpu_to_gpu), .{ .canary = cpu_to_gpu_canary });
        errdefer _ = self.cpu_to_gpu_gpa.deinit();
    }

    pub fn deinit(self: *GpuMemory) void {
        // SafeAllocator tracks CPU lifetimes only, so the caller must gate every GPU free here by device idle or a timeline value.
        const gpu_leaks = self.gpu_only_gpa.deinit();
        const cpu_leaks = self.cpu_to_gpu_gpa.deinit();
        if (gpu_leaks != 0 or cpu_leaks != 0) {
            std.log.err("GpuMemory.deinit: {d} leaked gpu_only allocations, {d} leaked cpu_to_gpu allocations", .{ gpu_leaks, cpu_leaks });
        }
        self.backing_allocator.deinit();
    }

    pub fn gpuOnly(self: *GpuMemory) std.mem.Allocator {
        return self.gpu_only_gpa.allocator();
    }

    pub fn cpuToGpu(self: *GpuMemory) std.mem.Allocator {
        return self.cpu_to_gpu_gpa.allocator();
    }

    /// The device address of `ptr`, an allocation from `pool`.
    pub fn deviceAddress(self: *GpuMemory, dev: DeviceProxy, pool: core.MemoryPool, ptr: *anyopaque) u64 {
        const info = self.backing_allocator.getBufferAndOffset(pool, ptr);
        return bufferAddress(dev, info.buffer) + info.offset;
    }
};

/// Per-frame data the CPU writes and shaders read: a host-visible slice for the writes and a
/// device-local copy for the reads, refreshed by `recordUpload`. Shaders must never read `host`,
/// which lives in system memory, so every read would cross PCIe.
pub const HostMirror = struct {
    host: []align(cull_buffer_alignment.toByteUnits()) u8 = &.{},
    device: []align(cull_buffer_alignment.toByteUnits()) u8 = &.{},

    pub fn init(memory: *GpuMemory, len: usize) !HostMirror {
        const cpu_to_gpu = memory.cpuToGpu();
        const host = try cpu_to_gpu.alignedAlloc(u8, cull_buffer_alignment, len);
        errdefer cpu_to_gpu.free(host);
        @memset(host, 0);
        return .{ .host = host, .device = try memory.gpuOnly().alignedAlloc(u8, cull_buffer_alignment, len) };
    }

    pub fn deinit(self: HostMirror, memory: *GpuMemory) void {
        if (self.host.len > 0) memory.cpuToGpu().free(self.host);
        if (self.device.len > 0) memory.gpuOnly().free(self.device);
    }

    /// Records the host-to-device copy. The caller orders it after earlier reads of `device`
    /// and before this frame's reads.
    pub fn recordUpload(self: HostMirror, memory: *GpuMemory, dev: DeviceProxy, cmd: vk.CommandBuffer) void {
        self.recordPrefixUpload(memory, dev, cmd, self.host.len);
    }

    /// Like `recordUpload`, but copies only the first `len` bytes, for a frame that wrote no more.
    pub fn recordPrefixUpload(self: HostMirror, memory: *GpuMemory, dev: DeviceProxy, cmd: vk.CommandBuffer, len: usize) void {
        std.debug.assert(len <= self.host.len);
        // Vulkan rejects zero-size copies, and an empty prefix, such as no block palettes, has nothing to copy.
        if (len == 0) return;
        const src = memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, self.host.ptr);
        const dst = memory.backing_allocator.getBufferAndOffset(.gpu_only, self.device.ptr);
        const copy: vk.BufferCopy = .{ .src_offset = src.offset, .dst_offset = dst.offset, .size = len };
        dev.cmdCopyBuffer(cmd, src.buffer, dst.buffer, (&copy)[0..1]);
    }

    /// The descriptor of the device copy.
    pub fn deviceInfo(self: HostMirror, memory: *GpuMemory) vk.DescriptorBufferInfo {
        const location = memory.backing_allocator.getBufferAndOffset(.gpu_only, self.device.ptr);
        return .{ .buffer = location.buffer, .offset = location.offset, .range = self.device.len };
    }

    pub fn deviceAddress(self: HostMirror, memory: *GpuMemory, dev: DeviceProxy) u64 {
        return memory.deviceAddress(dev, .gpu_only, self.device.ptr);
    }
};

pub fn bufferAddress(dev: DeviceProxy, buffer: vk.Buffer) u64 {
    return dev.getBufferDeviceAddress(&.{ .buffer = buffer });
}

pub const max_batch = 512;

/// Upper bound on transfer back-pressure waits. A timeout means the GPU stalled and must be reported.
pub const transfer_wait_timeout_ns: u64 = 5 * std.time.ns_per_s;

/// One uploaded meshlet mesh (see meshlet.zig) in the shared face buffer.
pub const MeshBuffer = struct {
    /// Byte offset of the mesh's region in the face buffer, a multiple of 4.
    byte_offset: vk.DeviceSize,
    byte_count: vk.DeviceSize,
    group_ends: [meshlet.group_count]u16,
    gpu_index: u32,

    /// Task batches the mesh needs when every direction is visible, plus its grass batches.
    pub fn batchCount(self: MeshBuffer) u32 {
        var count: u32 = 0;
        var start: u32 = 0;
        for (self.group_ends) |end| {
            count += std.math.divCeil(u32, end - start, batch_meshlets) catch unreachable;
            start = end;
        }
        return count;
    }
};

pub const UploadResult = struct {
    mesh: MeshBuffer,
    staging_slice: []u8,
    /// Max graphics value the face regions in this upload depend on (0 if none).
    safe_graphics: u64,
};

const RetiredFaceBuffer = struct {
    slice: []align(256) u8,
    graphics_timeline_value: u64,
};

/// Waits for a timeline semaphore to reach `value`. The raw result lets callers tell completion from a stall.
fn waitTimelineValue(dev: DeviceProxy, semaphore: vk.Semaphore, value: u64, timeout: u64) !vk.Result {
    return dev.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = (&semaphore)[0..1],
        .p_values = (&value)[0..1],
    }, timeout);
}

/// Async transfer-queue upload pipeline: staging ring, shared face buffer, pool reservoir, submissions.
pub const MeshUploader = struct {
    vk_ctx: *VulkanContext,
    allocator: std.mem.Allocator,
    dev: DeviceProxy,
    memory: *GpuMemory,
    single_time: *core.SingleTime,

    staging_ring: StagingRing,
    /// The staging ring's single backing VkBuffer and the offset of `mapping[0]` in it. Slices derive arithmetically.
    staging_buffer: vk.Buffer = .null_handle,
    staging_buffer_offset: vk.DeviceSize = 0,
    region_allocator: GpuRegionAllocator,
    pool_reservoir: CommandPoolReservoir = .{},
    retired_face_buffers: std.ArrayList(RetiredFaceBuffer) = .empty,
    retired_face_buffers_mutex: std.Io.Mutex = .init,

    /// Serializes resource acquisition. Every holder outside it is fully provisioned, so flush-and-wait waits on the GPU.
    admission_mutex: std.Io.Mutex = .init,
    /// Reservations not yet in the submission batch. Their copies target the buffer they were
    /// reserved in, so a grow waits for zero and flushes before it copies and retires that buffer.
    open_reservations: std.atomic.Value(u32) = .init(0),

    flusher: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, std.Io) anyerror!void } = null,
    /// Monotonic ns of the last transfer-stall log, to throttle repeated warnings.
    /// Under `admission_mutex`: only `reserveUpload` waits on transfers.
    last_transfer_stall_log: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        vk_ctx: *VulkanContext,
        memory: *GpuMemory,
        single_time: *core.SingleTime,
        initial_face_bytes: vk.DeviceSize,
        initial_staging_bytes: vk.DeviceSize,
    ) !MeshUploader {
        var self: MeshUploader = .{
            .vk_ctx = vk_ctx,
            .allocator = allocator,
            .dev = vk_ctx.dev,
            .memory = memory,
            .single_time = single_time,
            .staging_ring = undefined,
            .region_allocator = undefined,
        };

        const face_slice = try memory.gpuOnly().alignedAlloc(u8, buf_align, initial_face_bytes);
        const face_buf_info = memory.backing_allocator.getBufferAndOffset(.gpu_only, face_slice.ptr);
        self.region_allocator = .init(allocator, face_slice, face_buf_info.buffer, face_buf_info.offset);
        errdefer self.region_allocator.deinit(memory.gpuOnly());

        self.staging_ring = try StagingRing.init(allocator, memory.cpuToGpu(), initial_staging_bytes);
        errdefer self.staging_ring.deinit(memory.cpuToGpu());
        // The ring is one allocation: cache its buffer once so per-upload slice addressing needs no map scan.
        const staging_info = memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, self.staging_ring.mapping.ptr);
        self.staging_buffer = staging_info.buffer;
        self.staging_buffer_offset = staging_info.offset;

        try self.pool_reservoir.init(self.dev, vk_ctx.transfer_queue_family_index, &vk_ctx.vkalloc);
        return self;
    }

    pub fn deinit(self: *MeshUploader) void {
        // Every upload reservation must reach the batch or cancel before this frees the backing memory.
        std.debug.assert(self.open_reservations.load(.acquire) == 0);
        for (self.retired_face_buffers.items) |entry| self.memory.gpuOnly().free(entry.slice);
        self.retired_face_buffers.deinit(self.allocator);

        self.pool_reservoir.deinit(self.dev, &self.vk_ctx.vkalloc);
        self.staging_ring.deinit(self.memory.cpuToGpu());
        self.region_allocator.deinit(self.memory.gpuOnly());
    }

    /// Registers the renderer's flush callback, invoked when the uploader must free staging, pools, or regions.
    pub fn setFlush(self: *MeshUploader, ctx: *anyopaque, flush_fn: *const fn (*anyopaque, std.Io) anyerror!void) void {
        self.flusher = .{ .ctx = ctx, .func = flush_fn };
    }

    fn flush(self: *MeshUploader, io: std.Io) !void {
        if (self.flusher) |flusher| try flusher.func(flusher.ctx, io);
    }

    /// Everything an upload needs, acquired all-or-nothing: slot 0 is opaque, slot 1 transparent. A zero size holds
    /// null in both arrays, and a staging slice is exactly its region's size.
    pub const UploadReservation = struct {
        borrowed: CommandPoolReservoir.Borrowed,
        staging: [2]?[]u8,
        regions: [2]?GpuRegionAllocator.AllocResult,
    };

    pub fn reserveUpload(self: *MeshUploader, io: std.Io, sizes: [2]vk.DeviceSize) !UploadReservation {
        self.admission_mutex.lockUncancelable(io);
        defer self.admission_mutex.unlock(io);

        const borrowed = try self.borrowPool(io);
        errdefer self.returnPool(borrowed);

        const staging = try self.allocStagingPair(io, sizes);
        errdefer self.cancelStagingSlices(io, staging);

        var regions: [2]?GpuRegionAllocator.AllocResult = .{ null, null };
        errdefer self.freeReservedRegions(io, regions, staging);
        for (sizes, &regions) |size, *slot| {
            if (size > 0) slot.* = try self.allocRegion(io, size);
        }
        // The second region's allocation may have grown the buffer under the first, and a grow keeps offsets.
        const current = self.region_allocator.binding();
        for (&regions) |*slot| if (slot.*) |*region| {
            region.buffer = current.buffer;
            region.buffer_offset = current.offset;
        };

        _ = self.open_reservations.fetchAdd(1, .acq_rel);
        return .{ .borrowed = borrowed, .staging = staging, .regions = regions };
    }

    /// Marks a reservation's upload as appended to the submission batch.
    pub fn closeReservation(self: *MeshUploader) void {
        _ = self.open_reservations.fetchSub(1, .acq_rel);
    }

    /// Releases a reservation whose upload never reached submission.
    pub fn cancelReservation(self: *MeshUploader, io: std.Io, reservation: UploadReservation) void {
        self.cancelStagingSlices(io, reservation.staging);
        self.freeReservedRegions(io, reservation.regions, reservation.staging);
        self.returnPool(reservation.borrowed);
        self.closeReservation();
    }

    /// Cancels in reverse so each retraction lets the next earlier entry retract too.
    fn cancelStagingSlices(self: *MeshUploader, io: std.Io, staging: [2]?[]u8) void {
        inline for (.{ 1, 0 }) |index| {
            if (staging[index]) |slice| self.staging_ring.cancel(io, slice);
        }
    }

    fn freeReservedRegions(self: *MeshUploader, io: std.Io, regions: [2]?GpuRegionAllocator.AllocResult, staging: [2]?[]u8) void {
        const graphics_val = self.vk_ctx.frame_number.load(.acquire);
        for (regions, staging) |region, slice| {
            if (region) |res| self.region_allocator.freeRegion(io, res.offset, slice.?.len, graphics_val);
        }
    }

    fn borrowPool(self: *MeshUploader, io: std.Io) !CommandPoolReservoir.Borrowed {
        while (true) {
            if (self.pool_reservoir.tryBorrowPool()) |borrowed_pool| return borrowed_pool;
            try self.flush(io);
            // Every pool belongs to an in-flight upload, so the transfer timeline bounds the wait.
            try self.waitForTransferCompletion(io);
        }
    }

    pub fn returnPool(self: *MeshUploader, borrowed: CommandPoolReservoir.Borrowed) void {
        self.pool_reservoir.returnPool(self.dev, borrowed);
    }

    /// Blocks until the transfer queue completes one more batch, or returns when idle. A timeout logs instead of hanging.
    fn waitForTransferCompletion(self: *MeshUploader, io: std.Io) !void {
        try io.checkCancel();
        const last_submitted = self.vk_ctx.transfer_semaphore_value.load(.monotonic);
        const completed = try self.dev.getSemaphoreCounterValue(self.vk_ctx.transfer_semaphore);
        if (completed >= last_submitted) return;
        const wait_value = completed + 1;
        const result = try waitTimelineValue(self.dev, self.vk_ctx.transfer_semaphore, wait_value, transfer_wait_timeout_ns);
        if (result != .success) self.logTransferStall(io, wait_value, completed, last_submitted);
    }

    /// Logs a stalled transfer wait at most once per second. The counter did not advance within the timeout.
    fn logTransferStall(self: *MeshUploader, io: std.Io, wait_value: u64, completed: u64, last_submitted: u64) void {
        const now_ns: u64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        if (now_ns -| self.last_transfer_stall_log < std.time.ns_per_s) return;
        self.last_transfer_stall_log = now_ns;
        std.log.warn("MeshUploader: transfer queue stalled {d}s waiting for value {d} (counter {d}, submitted {d}); GPU may be stuck", .{
            transfer_wait_timeout_ns / std.time.ns_per_s,
            wait_value,
            completed,
            last_submitted,
        });
    }

    fn allocStagingPair(self: *MeshUploader, io: std.Io, sizes: [2]vk.DeviceSize) ![2]?[]u8 {
        while (true) {
            if (try self.staging_ring.allocPair(io, sizes)) |slices| return slices;
            try self.flush(io);
            // A full ring owns staging that only the GPU can release. Wait on the next completion.
            try self.waitForTransferCompletion(io);
        }
    }

    pub fn cancelStaging(self: *MeshUploader, io: std.Io, slice: []u8) void {
        self.staging_ring.cancel(io, slice);
    }

    pub fn bindStaging(self: *MeshUploader, io: std.Io, slice: []u8, timeline_value: u64) void {
        self.staging_ring.bind(io, slice, timeline_value);
    }

    /// The buffer and byte offset of a staging slice. The ring is a single allocation, so the
    /// address comes from arithmetic, not a scan of the backing allocator under its mutex.
    pub fn stagingBinding(self: *const MeshUploader, slice: []const u8) struct { buffer: vk.Buffer, offset: vk.DeviceSize } {
        const base = @intFromPtr(self.staging_ring.mapping.ptr);
        const addr = @intFromPtr(slice.ptr);
        std.debug.assert(addr >= base and addr + slice.len <= base + self.staging_ring.mapping.len);
        return .{ .buffer = self.staging_buffer, .offset = self.staging_buffer_offset + @as(vk.DeviceSize, addr - base) };
    }

    /// True when transfer and graphics share a queue family, so submits share the graphics queue mutex.
    fn sharedQueue(self: *const MeshUploader) bool {
        return self.vk_ctx.transfer_queue_family_index == self.vk_ctx.queue_family_index;
    }

    /// Dedicated transfer mutex on a distinct family, the shared queue mutex otherwise.
    fn transferLock(self: *MeshUploader) *std.Io.Mutex {
        return if (self.sharedQueue()) &self.vk_ctx.queue_mutex else &self.vk_ctx.transfer_queue_mutex;
    }

    fn allocRegion(self: *MeshUploader, io: std.Io, buffer_size: vk.DeviceSize) !GpuRegionAllocator.AllocResult {
        while (true) {
            if (self.region_allocator.allocRegion(io, buffer_size)) |result| return result;

            // The caller holds `admission_mutex`, so no reservation opens meanwhile, and open ones
            // reach the batch without it. Flushing after they close submits their copies.
            while (self.open_reservations.load(.acquire) > 0) std.Thread.yield() catch {};
            try self.flush(io);

            // Device allocation is slow, so it happens before the queue locks the frame thread needs.
            const new_slice = try self.memory.gpuOnly().alignedAlloc(u8, buf_align, try self.region_allocator.nextCapacity(io));
            var unused_slice: ?@TypeOf(new_slice) = new_slice;
            defer if (unused_slice) |slice| self.memory.gpuOnly().free(slice);

            // Drain the GPU before swapping, without the queue mutex. Concurrent growers double-drain, and the retry makes that benign.
            try self.vk_ctx.waitSubmittedFrames();

            const transfer_done_val = self.vk_ctx.transfer_semaphore_value.load(.acquire);
            if (transfer_done_val > 0) _ = try waitTimelineValue(self.dev, self.vk_ctx.transfer_semaphore, transfer_done_val, std.math.maxInt(u64));

            // Exclude concurrent transfer submits across the swap and copy. Lock order is always transfer then graphics.
            const exclusive_transfer = !self.sharedQueue();
            if (exclusive_transfer) self.vk_ctx.transfer_queue_mutex.lockUncancelable(io);
            defer if (exclusive_transfer) self.vk_ctx.transfer_queue_mutex.unlock(io);

            self.vk_ctx.queue_mutex.lockUncancelable(io);
            defer self.vk_ctx.queue_mutex.unlock(io);

            // Another thread may have grown the buffer while we drained, so retry first.
            if (self.region_allocator.allocRegion(io, buffer_size)) |result| return result;

            std.log.info("growing face data buffer...", .{});
            const face_buf_info = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, new_slice.ptr);
            const grow_info = self.region_allocator.grow(io, new_slice, face_buf_info.buffer, face_buf_info.offset) orelse continue;
            unused_slice = null;

            const cmd = try self.single_time.begin();
            self.dev.cmdCopyBuffer2(cmd, &.{
                .src_buffer = grow_info.old_buffer,
                .dst_buffer = face_buf_info.buffer,
                .region_count = 1,
                .p_regions = (&vk.BufferCopy2{
                    .src_offset = grow_info.old_buffer_offset,
                    .dst_offset = face_buf_info.offset,
                    .size = grow_info.old_used,
                })[0..1],
            });

            self.single_time.endLocked(cmd) catch {
                @panic("MeshUploader.allocRegion: GPU command submission or wait failed - cannot safely continue");
            };

            self.retired_face_buffers_mutex.lockUncancelable(io);
            defer self.retired_face_buffers_mutex.unlock(io);
            self.retired_face_buffers.append(self.allocator, .{
                .slice = grow_info.old_slice,
                .graphics_timeline_value = self.vk_ctx.frame_number.load(.acquire) + VulkanContext.max_frames_in_flight,
            }) catch |err| {
                // A frame recorded before the swap may still bind the old buffer, so leak it rather than use-after-free.
                std.log.err("MeshUploader.allocRegion: failed to queue old face buffer for retirement ({any}); leaking it", .{err});
            };

            std.log.info("face data buffer grown", .{});
        }
    }

    pub fn freeMesh(self: *MeshUploader, io: std.Io, mesh: MeshBuffer, current_graphics_val: u64) void {
        self.region_allocator.freeRegion(io, mesh.byte_offset, mesh.byte_count, current_graphics_val);
    }

    /// Frees many mesh regions with one merge instead of one sorted insertion each. Single-mesh paths keep `freeMesh`.
    pub fn freeMeshRegions(self: *MeshUploader, io: std.Io, regions: []GpuRegionAllocator.FreedRegion) void {
        self.region_allocator.freeRegions(io, regions);
    }

    /// Submits on the transfer queue, waiting on graphics only as far as reused face regions need.
    pub fn submitToTransferQueue(self: *MeshUploader, io: std.Io, cmds: []const vk.CommandBuffer, wait_graphics_value: u64) !u64 {
        const count = cmds.len;
        if (count == 0) return self.vk_ctx.transfer_semaphore_value.load(.monotonic);
        std.debug.assert(count <= max_batch);

        const zone_queue = tracy.Zone.begin(.{ .src = @src(), .name = "submitToTransferQueue_lock" });
        const lock = self.transferLock();
        lock.lockUncancelable(io);
        zone_queue.end();
        defer lock.unlock(io);

        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "submitToTransferQueue" });
        defer zone.end();

        // Advance the counter only after the submit succeeds, or later waits on an unsignaled value block forever.
        const next_val = self.vk_ctx.transfer_semaphore_value.load(.monotonic) + 1;

        var cb_submit_infos: [max_batch]vk.CommandBufferSubmitInfo = undefined;
        for (cb_submit_infos[0..count], cmds) |*info, cmd| info.* = .{ .command_buffer = cmd, .device_mask = 0 };

        const submit_info: vk.SubmitInfo2 = .{
            .flags = .{},
            .wait_semaphore_info_count = 1,
            .p_wait_semaphore_infos = (&vk.SemaphoreSubmitInfo{
                .semaphore = self.vk_ctx.graphics_timeline_semaphore,
                .value = wait_graphics_value,
                .stage_mask = .{ .all_transfer = true },
                .device_index = 0,
            })[0..1],
            .command_buffer_info_count = @intCast(count),
            .p_command_buffer_infos = cb_submit_infos[0..count].ptr,
            .signal_semaphore_info_count = 1,
            .p_signal_semaphore_infos = (&vk.SemaphoreSubmitInfo{
                .semaphore = self.vk_ctx.transfer_semaphore,
                .value = next_val,
                .stage_mask = .{ .all_transfer = true },
                .device_index = 0,
            })[0..1],
        };

        try self.dev.queueSubmit2(self.vk_ctx.transfer_queue, (&submit_info)[0..1], .null_handle);
        self.vk_ctx.transfer_semaphore_value.store(next_val, .monotonic);

        return next_val;
    }

    pub fn retireStaging(self: *MeshUploader, io: std.Io, current_transfer_val: u64) void {
        self.staging_ring.retire(io, current_transfer_val);
    }

    pub fn processRetiredFaceBuffers(self: *MeshUploader, io: std.Io, current_graphics_val: u64) void {
        // A dedicated lock, not the queue mutex: freeing is slow and must not stall submission.
        self.retired_face_buffers_mutex.lockUncancelable(io);
        defer self.retired_face_buffers_mutex.unlock(io);
        // Scans from the tail so `swapRemove` never revisits a moved element.
        const items = &self.retired_face_buffers;
        var i: usize = items.items.len;
        while (i > 0) {
            i -= 1;
            const entry = items.items[i];
            if (current_graphics_val >= entry.graphics_timeline_value) {
                self.memory.gpuOnly().free(entry.slice);
                _ = items.swapRemove(i);
            }
        }
    }

    /// Snapshot once per frame so every barrier and bind agrees on the face buffer despite a concurrent grow.
    pub fn faceBinding(self: *MeshUploader) GpuRegionAllocator.Binding {
        return self.region_allocator.binding();
    }

    fn faceBufferBarrier(
        self: *MeshUploader,
        cmd_buffer: vk.CommandBuffer,
        binding: GpuRegionAllocator.Binding,
        src_stage: vk.PipelineStageFlags2,
        src_access: vk.AccessFlags2,
        dst_stage: vk.PipelineStageFlags2,
        dst_access: vk.AccessFlags2,
    ) void {
        if (binding.used == 0) return;
        core.pipelineBarrier(cmd_buffer, self.dev, vk.BufferMemoryBarrier2, (&core.makeBufferBarrier2(
            binding.buffer,
            binding.offset,
            binding.used,
            src_stage,
            src_access,
            dst_stage,
            dst_access,
        ))[0..1]);
    }

    /// The stages that read meshlet data and write meshlet visibility words.
    const face_stages: vk.PipelineStageFlags2 = .{ .compute_shader = true, .task_shader_ext = true, .mesh_shader_ext = true };

    /// Acquire side: makes the upload batch's transfer writes visible to this frame's shaders.
    pub fn cmdAcquireFaceBuffer(self: *MeshUploader, cmd_buffer: vk.CommandBuffer, binding: GpuRegionAllocator.Binding) void {
        self.faceBufferBarrier(cmd_buffer, binding, .{ .all_transfer = true }, .{ .transfer_write = true }, face_stages, .{ .shader_read = true, .shader_write = true });
    }

    /// Release side: makes this frame's shader reads and writes available before a later upload or grow.
    pub fn cmdReleaseFaceBuffer(self: *MeshUploader, cmd_buffer: vk.CommandBuffer, binding: GpuRegionAllocator.Binding) void {
        self.faceBufferBarrier(cmd_buffer, binding, face_stages, .{ .shader_read = true, .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true, .transfer_write = true });
    }
};

/// Meshlets per task batch: one task workgroup tests a batch with one lane each.
/// Must equal `batch_meshlets` in meshlet.glsl. The batch word packs count - 1 into 5 bits there.
pub const batch_meshlets: u32 = 32;

/// One chunk mesh as the culling shaders see it. Mirrors `Instance` in meshlet.glsl.
pub const Instance = extern struct {
    /// xyz: block (0, 0, 0)'s center relative to the scene anchor (`Eye`), or to the eye for a dynamic instance,
    /// w: block scale.
    origin_scale: [4]f32 align(16),
    /// First word of the mesh in the face buffer.
    data_word: u32,
    /// Zero marks an inactive slot.
    meshlet_count: u32,
    flags: Flags,
    /// Exclusive meshlet end per group (`meshlet.group_count`), two u16 per word.
    group_ends: [4]u32,
    _pad: u32 = 0,

    pub const Flags = packed struct(u32) {
        transparent: bool,
        /// A GPU-voxelized object: voxelize.comp writes the whole instance every frame and its meshlets live in the dynamic face buffer.
        dynamic: bool = false,
        _: u30 = 0,
    };

    pub const inactive: Instance = .{ .origin_scale = @splat(0), .data_word = 0, .meshlet_count = 0, .flags = .{ .transparent = false }, .group_ends = @splat(0) };

    pub fn packGroupEnds(ends: [meshlet.group_count]u16) [4]u32 {
        var padded: [8]u16 = @splat(0);
        padded[0..ends.len].* = ends;
        var packed_ends: [4]u32 = undefined;
        for (&packed_ends, 0..) |*word, i| word.* = @as(u32, padded[2 * i]) | @as(u32, padded[2 * i + 1]) << 16;
        return packed_ends;
    }
};

/// One culling and drawing viewpoint (main camera or shadow tile). Mirrors `View` in meshlet.glsl.
pub const View = extern struct {
    /// Maps camera-relative positions to clip space, GLSL column-major.
    projview: [16]f32 align(16),
    /// Camera-relative frustum planes. Inside when dot(xyz, p) + w >= 0.
    planes: [6][4]f32,
    /// xyz: `Eye.block`, w: smallest chunk size that casts (shadow views).
    eye: [4]f32,
    pyramid_size: [2]f32,
    mip_count: u32,
    flags: Flags,
    /// Face directions that can face the view at all.
    direction_mask: u32,
    /// Bit of the meshlet and instance visibility words this view records into.
    visibility_bit: u32,
    /// List index per `Phase`.
    lists: [3]u32,
    /// `Eye.fraction`.
    eye_fraction: [3]f32 = @splat(0),
    /// Camera-relative position per unit clip w, affine in the pixel coordinate:
    /// `(x * ray_x + y * ray_y + ray_origin) / gl_FragCoord.w`. Fragment stages rebuild the
    /// position this way so the mesh stage outputs only `gl_Position`. The w components hold the
    /// texture shift along x, y and z (`textureShift`), so no face outputs a uv. Zero for shadow views.
    ray_x: [4]f32 align(16) = @splat(0),
    ray_y: [4]f32 align(16) = @splat(0),
    ray_origin: [4]f32 align(16) = @splat(0),

    pub const Flags = packed struct(u32) {
        occlusion: bool,
        shadow: bool,
        _: u30 = 0,
    };

    pub const all_directions: u32 = (1 << meshlet.direction_count) - 1;
};

/// The camera as the shaders see it. Static instance origins are f32 offsets from a whole-block scene anchor near the
/// camera, so subtracting the eye's whole blocks from them is exact in f32, and only the small fraction rounds.
pub const Eye = struct {
    /// Whole blocks from the anchor to the eye.
    block: @Vector(3, f32),
    /// The rest of the way, in [0, 1].
    fraction: @Vector(3, f32),
    /// The world point the shaders' camera-relative space starts at, exactly anchor + block + fraction.
    position: @Vector(3, f64),

    /// `anchor` holds whole blocks.
    pub fn init(anchor: @Vector(3, f64), view_pos: @Vector(3, f64)) Eye {
        const offset = view_pos - anchor;
        const block = @floor(offset);
        const fraction: @Vector(3, f32) = @floatCast(offset - block);
        return .{ .block = @floatCast(block), .fraction = fraction, .position = anchor + block + @as(@Vector(3, f64), fraction) };
    }

    /// The world point anchor + block, which dynamic instance origins count from (`instanceWholeOffset`).
    pub fn wholePosition(self: Eye) @Vector(3, f64) {
        return self.position - @as(@Vector(3, f64), self.fraction);
    }
};

/// One batch list. The leading three words are the indirect mesh-task dispatch. Mirrors `ListState` in meshlet.glsl.
pub const ListState = extern struct {
    group_x: u32 = 0,
    group_y: u32 = 0,
    group_z: u32 = 0,
    count: u32 = 0,
    base: u32,
    capacity: u32,
    /// Nonzero when list_finalize.comp capped the dispatch and dropped batches. The per-frame counter reset must zero it.
    dropped: u32 = 0,
    _pad: u32 = 0,
};

/// GPU counters for the debug overlay. Mirrors `Stats` in meshlet.glsl.
pub const Stats = extern struct {
    frustum_culled: u32 = 0,
    occluded_instances: u32 = 0,
    occluded_meshlets: u32 = 0,
    batch_overflow: u32 = 0,
    main_meshlets: [3]u32 = @splat(0),
    main_faces: [3]u32 = @splat(0),
    shadow_meshlets: u32 = 0,
    shadow_faces: u32 = 0,
    _pad: [2]u32 = @splat(0),
};

/// The per-frame root shaders reach via push constants, followed by `max_views` views. Mirrors `GlobalsBuffer` in meshlet.glsl.
/// The wave layers `WaterParams` holds. Mirrors `max_wave_layers` in meshlet.glsl.
pub const max_wave_layers = 3;

/// One layer of scrolling gradient noise the waves sum (`waveNormal` in transparent_frag.frag). Mirrors `WaveLayer` in
/// meshlet.glsl.
pub const WaveLayer = extern struct {
    /// The noise lattice position of the camera's whole block this frame: its whole cell and the fraction past it.
    cell: [2]i32 = @splat(0),
    offset: [2]f32 = @splat(0),
    /// Lattice cells per block.
    frequency: f32 = 0,
    /// The steepest the layer tilts the surface.
    strength: f32 = 0,
    _pad: [2]u32 = @splat(0),
};

/// This frame's water shading inputs (chunk_renderer/water.zig). Mirrors `WaterParams` in meshlet.glsl.
pub const WaterParams = extern struct {
    /// The camera's whole block along world x and z, so the warp pattern stays world-anchored.
    eye_block: [2]i32 = @splat(0),
    /// Seconds, wrapped so f32 keeps its precision.
    time: f32 = 0,
    layer_count: u32 = 0,
    /// How steep each finer octave of a layer is next to the last (`WindOptions.choppiness`).
    octave_gain: f32 = 0,
    /// The farthest the warp moves a lattice point, in blocks (`WindOptions.turbulence`).
    warp_reach: f32 = 0,
    /// Where the warp is in its drift through patterns, wrapped so f32 keeps its precision.
    warp_phase: f32 = 0,
    _pad: u32 = 0,
    layers: [max_wave_layers]WaveLayer = @splat(.{}),
    eye: EyeMedium = .{},
};

/// The grass wind grid's most cells per side; its buffer holds this many squared.
pub const grass_wind_max_cells = 512;
/// The grass wind grid's finest cells are 2^-this blocks wide: a quarter block.
pub const grass_wind_max_shift = 2;

/// This frame's grass blades (grass.task and grass.mesh). Mirrors `GrassParams` in meshlet.glsl.
pub const GrassParams = extern struct {
    /// Blocks from the camera within which grass draws. Zero draws none.
    radius: f32 = 0,
    /// How far, in blocks, the wind leans a blade's top at full strength.
    sway: f32 = 0,
    /// The share of a grass face the blades' roots cover.
    density: f32 = 0,
    /// The nearest level's grass cubes are 2^-shift blocks wide; each farther level has one subdivision fewer, down to
    /// `end_shift`. Both are signed: -1 gives 2-block cubes.
    shift: i32 = 0,
    /// The wind noise: lattice cells per block and per second for the lean's direction and its gusts.
    turn_frequency: f32 = 0,
    turn_speed: f32 = 0,
    gust_frequency: f32 = 0,
    gust_speed: f32 = 0,
    /// How much the gusts vary the lean: 0 not at all, 1 from calm to full sway.
    gust_strength: f32 = 0,
    /// Octaves of wind noise, each twice as fine and half as strong as the last.
    octaves: u32 = 1,
    /// The nearest level's radius in blocks, and the split blend between even (0) and log (1) spacing out to `radius`.
    lod_near_radius: f32 = 0,
    lod_lambda: f32 = 0,
    /// How strongly the wind moves a blade's cubes under water, from 0 (still) to 1 (as in air).
    underwater_wind: f32 = 0,
    /// Nonzero draws blades out of side faces too.
    side_grass: u32 = 0,
    /// How far a side blade's tip sags under gravity, as a share of the blade's length, from 0 to 1.
    side_droop: f32 = 0,
    /// The blade length in blocks of a material whose relative grass_height is 1, and the longest blade any material grows.
    height: f32 = 0,
    max_height: f32 = 0,
    /// The farthest level's subdivisions, at most `shift`.
    end_shift: i32 = 0,
    /// Blocks from the camera past which blades do not sway, and past which every blade of a block leans together.
    sway_radius: f32 = 0,
    block_sway_radius: f32 = 0,
    /// The wind grid grass_wind.comp fills: cells per side (0 draws no grass), 2^wind_shift cells per block, and the
    /// device address of its cells, which ChunkRenderer fills in.
    wind_size: u32 = 0,
    wind_shift: u32 = 0,
    wind: u64 = 0,
};

/// The voxel cloud levels of detail: each level is a square of cube columns, drawn by clouds.task in tiles of
/// `cloud_tile_columns` columns per side. The most levels match the grass's. Must equal meshlet.glsl.
pub const cloud_max_levels = 16;
pub const cloud_tile_columns: u32 = 8;
/// The most tiles one draw can launch: the guaranteed-minimum task dispatch total.
pub const cloud_max_tiles: u32 = 1 << 22;
/// Workgroups per row of a clouds.comp or clouds.task dispatch, which spreads a large one over two dimensions.
pub const cloud_dispatch_row: u32 = 1024;
/// The most noise lattice points, so the shaders' u32 point indices and the lattice dispatch stay in range.
pub const cloud_max_lattice_points: u32 = 1 << 30;

/// One cloud level: the low corner of its first column in blocks from the camera's whole block, at the band's base (a
/// whole number of cubes along x and z, so exact in f32), its cube width in blocks, its columns per side, its first tile
/// in the draw, and its own slice of the heightfield lattice.
pub const CloudLevel = extern struct {
    low: [3]f32 = @splat(0),
    scale: f32 = 0,
    columns: u32 = 0,
    first_tile: u32 = 0,
    /// The lattice over world x and z: the drifting lattice index of its first point and its points per side.
    lattice_origin: [2]i32 = @splat(0),
    lattice_size: [2]u32 = @splat(0),
    /// The camera's whole block in lattice points from the first point, and the blocks between points.
    lattice_shift: [2]f32 = @splat(0),
    lattice_spacing: f32 = 0,
    /// Lattice points per side of a base noise cell, the noise octaves the spacing resolves, and the level's first
    /// point in the lattice buffer.
    noise_cells: u32 = 0,
    octaves: u32 = 0,
    first_point: u32 = 0,
};

/// This frame's voxel clouds (chunk_renderer/clouds.zig `params`). Mirrors `CloudParams` in meshlet.glsl.
pub const CloudParams = extern struct {
    levels: [cloud_max_levels]CloudLevel = @splat(.{}),
    /// The original band base, and the height the thickest cloud tops reach above it. Each column's bottom extends
    /// below the base by its own height times `bottom_extension`.
    base: f32 = 0,
    height: f32 = 0,
    /// Zero draws no clouds.
    level_count: u32 = 0,
    /// Tiles every level holds together.
    tile_count: u32 = 0,
    /// Lattice points every level holds together, and the octaves the nearest level resolves, which every level's noise
    /// normalizes by, so a level that drops its finest octaves keeps the same scale.
    lattice_points: u32 = 0,
    octaves: u32 = 0,
    /// The noise's current time, in time steps of Morph Seconds: the whole step and how far past it.
    time_step: i32 = 0,
    time_fraction: f32 = 0,
    coverage: f32 = 0,
    radius: f32 = 0,
    /// `BlockMaterials.materialIndex(.cloud)`.
    material: u32 = 0,
    /// The extinction per block of cloud along the sun ray, scaled by the shadow strength. Zero casts no shadow.
    shadow_extinction: f32 = 0,
    /// The longest ray from the camera to any cloud face, which the sky-backed volume reference must reach so far
    /// entry and exit pairs still integrate (water.glsl `skyReach`).
    reach: f32 = 0,
    /// The flow noise's cell in lattice points, a power of two: `flow_size` of each level's own voxels, so coarser
    /// levels get coarser eddies.
    flow_shift: u32 = 0,
    /// The heightfield lattice's device address, which ChunkRenderer fills in.
    lattice: u64 = 0,
    /// The flow's speed, in blocks per second per unit of the flow noise's curl.
    flow_speed: f32 = 0,
    flow_octaves: u32 = 0,
    /// The flow noise's current time, in its own time steps: the whole step and how far past it.
    flow_time_step: i32 = 0,
    flow_time_fraction: f32 = 0,
    /// Seconds per flow noise time step, seconds per trace cycle, and how far through its cycle the first trace is.
    flow_seconds: f32 = 0,
    flow_cycle: f32 = 0,
    flow_phase: f32 = 0,
    /// Each column's bottom extension as a multiple of its noise height.
    bottom_extension: f32 = 0,
    /// Direct-light extinction per block below a cloud's top.
    bottom_darkness: f32 = 0,
    /// The fraction of direct light that passes through clouds regardless of thickness.
    light_transmission: f32 = 0,
    /// Keeps `Globals` a multiple of the `View` alignment that follows it.
    _pad: u32 = 0,
};

/// The medium in the camera's column (chunk_renderer/water.zig `eyeMedium`). Mirrors `EyeMedium` in meshlet.glsl.
pub const EyeMedium = extern struct {
    /// `BlockMaterials.materialIndex` of the medium the camera sits in, or `none` outside every medium.
    material: u32 = none,
    /// The material at the medium's open upper boundary, or `none` where it ends at an opaque ceiling or has none.
    /// A surfaceless cloud has an open boundary for light without a dielectric surface.
    surface_material: u32 = none,
    /// How far above the camera that medium ends: the open surface, or the ceiling, negative when the camera is above
    /// it. It dims the light reaching a camera inside.
    height: f32 = 0,
    _pad: u32 = 0,

    pub const none = std.math.maxInt(u32);
};

pub const Globals = extern struct {
    instances: u64,
    instance_visibility: u64,
    faces: u64,
    batches: u64,
    lists: u64,
    stats: u64,
    instance_count: u32,
    debug_flags: DebugFlags = .{},
    shadow_history: u64,
    /// Meshlets of the dynamic instances, rewritten every frame by voxelize.comp.
    dynamic_faces: u64,
    /// This frame's `VoxelFrame`.
    voxel_frame: u64,
    /// The block materials' device copy (`BlockMaterials`).
    materials: u64,
    /// This frame slot's `SkyParams` (`SkyRenderer.paramsAddress`), which reflections read the sky from.
    sky: u64,
    water: WaterParams = .{},
    grass: GrassParams = .{},
    clouds: CloudParams = .{},

    /// Debug views the shaders apply. Mirrors the `debug_*` constants in meshlet.glsl.
    pub const DebugFlags = packed struct(u32) {
        /// The mesh stage tags every face with a hash of its meshlet, and the fragment stages paint that color.
        meshlet_colors: bool = false,
        /// The volumes only absorb, scattering no light toward the camera (`RenderOptions.inside_transparent`).
        no_volume_scatter: bool = false,
        _: u30 = 0,
    };
};

/// The voxelized objects' addresses `Globals` carries.
pub const VoxelAddresses = struct {
    faces: u64,
    frame: u64,
};

/// Voxels along a voxelized brick's edge, which is a chunk's, so a brick's faces use the chunk meshlet format.
pub const voxel_brick_size: u32 = Chunk.ChunkSize;
pub const voxel_brick_columns: u32 = voxel_brick_size * voxel_brick_size;
pub const voxel_brick_cells: u32 = voxel_brick_columns * voxel_brick_size;
/// Palette words every voxelized meshlet reserves: one material per face at most. Must equal voxelize.comp.
pub const voxel_palette_words: u32 = meshlet.max_faces / 2;
pub const voxel_meshlet_stride: u32 = meshlet.header_words + voxel_palette_words + meshlet.max_faces;
/// A voxel instance's stub meshlet count, which only needs to be nonzero: voxelize.comp writes the real count before
/// any cull. This is the uncolored checkerboard bound (half the voxels show all six faces).
pub const voxel_brick_max_meshlets: u32 = 3 * voxel_brick_cells / meshlet.max_faces;
/// Per-brick state words (voxelize.comp `state_words`) and result words (`result_words`).
pub const voxel_state_words: u32 = 4;
pub const voxel_result_words: u32 = 5;

/// voxelize.comp's passes, in dispatch order. Must equal the `pass_*` constants there.
pub const VoxelPass = enum(u32) { bin_count, bin_scan, bin_scatter, fill, emit };

/// The counters voxelize.comp raises past capacity, so the CPU can grow the pools. Must equal `demand_*` there.
pub const VoxelDemand = enum(u32) { bins, pages, meshlet_words, scratch_words };
pub const voxel_demand_words = 4;

/// One object for voxelize.comp. Mirrors `VoxelParams` there.
pub const VoxelParams = extern struct {
    /// Rows of the affine model-to-grid map. Grid units are voxels, with voxel centers on whole coordinates and
    /// voxel (0, 0, 0) at the center of brick (0, 0, 0)'s first voxel.
    model_to_grid: [3][4]f32 align(16),
    first_triangle: u32,
    first_brick: u32,
    bricks: [3]u32,
    /// The object's texture indices start at this word of the palette buffer.
    palette_word: u32,
    /// Zero paints the object with its model's own colors and textures instead of block textures.
    palette_count: u32,
    /// The object's triangles are bin work items `work_first...`, none when reused.
    work_first: u32,
    /// The model's material 0 in the shared material table.
    first_material: u32,
    /// The object's bone 0 in the frame's bone buffer, three rows each.
    first_bone: u32,
    _pad: [2]u32 = @splat(0),
};

/// One brick of an object: one dynamic instance. Mirrors `VoxelBrick` in voxelize.comp.
pub const VoxelBrick = extern struct {
    /// The instance's origin_scale: the brick's voxel (0, 0, 0) center relative to `Eye.wholePosition`, and the voxel size.
    origin_scale: [4]f32 align(16),
    object: u32,
    instance: u32,
    /// The same brick's index in last frame's table when the frame copies last frame's meshlets of this pose instead
    /// of voxelizing them again, else `no_previous`. Every brick of an object agrees.
    previous: u32,
    _pad: u32 = 0,

    pub const no_previous: u32 = std.math.maxInt(u32);
};

/// Every voxel buffer address and this frame's counts. Mirrors `VoxelFrameBuffer` in voxelize.comp.
pub const VoxelFrame = extern struct {
    objects: u64,
    bricks: u64,
    vertices: u64,
    triangles: u64,
    palette: u64,
    pages: u64,
    occupancy: u64,
    parity: u64,
    state: u64,
    bin_starts: u64,
    bins: u64,
    results: u64,
    demand: u64,
    /// Per model material: its RGBA8 color, then its texture index or `voxel_no_texture`.
    materials: u64,
    /// Per texture: its first texel, width, height, and `voxel_texture_clamp` flags.
    textures: u64,
    /// Every model texture's RGBA8 texels, rows top first.
    texels: u64,
    /// Per triangle: three corner uvs.
    uvs: u64,
    /// Exposed colored faces and their colors, two words each, before emit packs them into meshlets.
    scratch: u64,
    /// Per model vertex: four joint indices, then four unorm8 weights summing to 255, one byte each.
    skins: u64,
    /// Per object bone: three rows of an affine map in normalized model space, `VoxelParams.first_bone` on.
    bones: u64,
    object_count: u32,
    brick_count: u32,
    work_count: u32,
    /// The meshlet pool this frame writes.
    pool: u32,
    bin_capacity: u32,
    page_capacity: u32,
    /// Words per meshlet pool.
    meshlet_capacity: u32,
    /// Bricks each result pool holds.
    brick_capacity: u32,
    /// Words the scratch pool holds.
    scratch_capacity: u32,
    // The `VoxelParams` array follows the header, and its buffer reference is 16-byte aligned.
    _pad: [3]u32 = @splat(0),
};

/// A material without a texture paints its color. Must equal voxelize.comp.
pub const voxel_no_texture: u32 = std.math.maxInt(u32);
/// A texture flag: uvs outside 0..1 clamp to the edge instead of repeating. Must equal voxelize.comp.
pub const voxel_texture_clamp: u32 = 1;
/// The most triangles a model may have: paint keeps a model triangle index in the low 24 bits of a voxel
/// (voxelize.comp `paint_triangle_mask`), and the last index at the farthest distance would read as unpainted.
pub const voxel_max_model_triangles: u32 = (1 << 24) - 1;

/// Push constants shared by every meshlet pipeline stage. Mirrors meshlet.glsl.
pub const PushConstants = extern struct {
    globals: u64,
    view: u32,
    phase: u32,
    /// xyz: unit direction toward the sun, w: day factor.
    sun: [4]f32,
};

pub const Phase = enum(u32) { early, late, transparent };

comptime {
    // Pin every size and field offset against meshlet.glsl. A same-size field reorder keeps @sizeOf valid.
    const mirrors = .{
        .{ Instance, 48, .{ .{ "origin_scale", 0 }, .{ "data_word", 16 }, .{ "meshlet_count", 20 }, .{ "flags", 24 }, .{ "group_ends", 28 }, .{ "_pad", 44 } } },
        .{ View, 272, .{ .{ "projview", 0 }, .{ "planes", 64 }, .{ "eye", 160 }, .{ "pyramid_size", 176 }, .{ "mip_count", 184 }, .{ "flags", 188 }, .{ "direction_mask", 192 }, .{ "visibility_bit", 196 }, .{ "lists", 200 }, .{ "eye_fraction", 212 }, .{ "ray_x", 224 }, .{ "ray_y", 240 }, .{ "ray_origin", 256 } } },
        .{ ListState, 32, .{ .{ "group_x", 0 }, .{ "group_y", 4 }, .{ "group_z", 8 }, .{ "count", 12 }, .{ "base", 16 }, .{ "capacity", 20 }, .{ "dropped", 24 }, .{ "_pad", 28 } } },
        .{ Stats, 56, .{ .{ "frustum_culled", 0 }, .{ "occluded_instances", 4 }, .{ "occluded_meshlets", 8 }, .{ "batch_overflow", 12 }, .{ "main_meshlets", 16 }, .{ "main_faces", 28 }, .{ "shadow_meshlets", 40 }, .{ "shadow_faces", 44 }, .{ "_pad", 48 } } },
        .{ Globals, 1472, .{ .{ "instances", 0 }, .{ "instance_visibility", 8 }, .{ "faces", 16 }, .{ "batches", 24 }, .{ "lists", 32 }, .{ "stats", 40 }, .{ "instance_count", 48 }, .{ "debug_flags", 52 }, .{ "shadow_history", 56 }, .{ "dynamic_faces", 64 }, .{ "voxel_frame", 72 }, .{ "materials", 80 }, .{ "sky", 88 }, .{ "water", 96 }, .{ "grass", 240 }, .{ "clouds", 336 } } },
        .{ CloudLevel, 64, .{ .{ "low", 0 }, .{ "scale", 12 }, .{ "columns", 16 }, .{ "first_tile", 20 }, .{ "lattice_origin", 24 }, .{ "lattice_size", 32 }, .{ "lattice_shift", 40 }, .{ "lattice_spacing", 48 }, .{ "noise_cells", 52 }, .{ "octaves", 56 }, .{ "first_point", 60 } } },
        .{ CloudParams, 1136, .{ .{ "levels", 0 }, .{ "base", 1024 }, .{ "height", 1028 }, .{ "level_count", 1032 }, .{ "tile_count", 1036 }, .{ "lattice_points", 1040 }, .{ "octaves", 1044 }, .{ "time_step", 1048 }, .{ "time_fraction", 1052 }, .{ "coverage", 1056 }, .{ "radius", 1060 }, .{ "material", 1064 }, .{ "shadow_extinction", 1068 }, .{ "reach", 1072 }, .{ "flow_shift", 1076 }, .{ "lattice", 1080 }, .{ "flow_speed", 1088 }, .{ "flow_octaves", 1092 }, .{ "flow_time_step", 1096 }, .{ "flow_time_fraction", 1100 }, .{ "flow_seconds", 1104 }, .{ "flow_cycle", 1108 }, .{ "flow_phase", 1112 }, .{ "bottom_extension", 1116 }, .{ "bottom_darkness", 1120 }, .{ "light_transmission", 1124 }, .{ "_pad", 1128 } } },
        .{ WaterParams, 144, .{ .{ "eye_block", 0 }, .{ "time", 8 }, .{ "layer_count", 12 }, .{ "octave_gain", 16 }, .{ "warp_reach", 20 }, .{ "warp_phase", 24 }, .{ "_pad", 28 }, .{ "layers", 32 }, .{ "eye", 128 } } },
        .{ EyeMedium, 16, .{ .{ "material", 0 }, .{ "surface_material", 4 }, .{ "height", 8 }, .{ "_pad", 12 } } },
        .{ GrassParams, 96, .{ .{ "radius", 0 }, .{ "sway", 4 }, .{ "density", 8 }, .{ "shift", 12 }, .{ "turn_frequency", 16 }, .{ "turn_speed", 20 }, .{ "gust_frequency", 24 }, .{ "gust_speed", 28 }, .{ "gust_strength", 32 }, .{ "octaves", 36 }, .{ "lod_near_radius", 40 }, .{ "lod_lambda", 44 }, .{ "underwater_wind", 48 }, .{ "side_grass", 52 }, .{ "side_droop", 56 }, .{ "height", 60 }, .{ "max_height", 64 }, .{ "end_shift", 68 }, .{ "sway_radius", 72 }, .{ "block_sway_radius", 76 }, .{ "wind_size", 80 }, .{ "wind_shift", 84 }, .{ "wind", 88 } } },
        .{ WaveLayer, 32, .{ .{ "cell", 0 }, .{ "offset", 8 }, .{ "frequency", 16 }, .{ "strength", 20 }, .{ "_pad", 24 } } },
        .{ VoxelParams, 96, .{ .{ "model_to_grid", 0 }, .{ "first_triangle", 48 }, .{ "first_brick", 52 }, .{ "bricks", 56 }, .{ "palette_word", 68 }, .{ "palette_count", 72 }, .{ "work_first", 76 }, .{ "first_material", 80 }, .{ "first_bone", 84 }, .{ "_pad", 88 } } },
        .{ VoxelBrick, 32, .{ .{ "origin_scale", 0 }, .{ "object", 16 }, .{ "instance", 20 }, .{ "previous", 24 }, .{ "_pad", 28 } } },
        .{ VoxelFrame, 208, .{ .{ "objects", 0 }, .{ "demand", 96 }, .{ "materials", 104 }, .{ "textures", 112 }, .{ "texels", 120 }, .{ "uvs", 128 }, .{ "scratch", 136 }, .{ "skins", 144 }, .{ "bones", 152 }, .{ "object_count", 160 }, .{ "brick_count", 164 }, .{ "work_count", 168 }, .{ "pool", 172 }, .{ "bin_capacity", 176 }, .{ "page_capacity", 180 }, .{ "meshlet_capacity", 184 }, .{ "brick_capacity", 188 }, .{ "scratch_capacity", 192 }, .{ "_pad", 196 } } },
        .{ PushConstants, 32, .{ .{ "globals", 0 }, .{ "view", 8 }, .{ "phase", 12 }, .{ "sun", 16 } } },
    };
    for (mirrors) |mirror| {
        if (@sizeOf(mirror[0]) != mirror[1]) @compileError(@typeName(mirror[0]) ++ " size mismatch with meshlet.glsl");
        for (mirror[2]) |field| {
            if (@offsetOf(mirror[0], field[0]) != field[1]) @compileError(@typeName(mirror[0]) ++ "." ++ field[0] ++ " offset mismatch with meshlet.glsl");
        }
    }
}

/// Shadow tiles one frame can render. Each gets its own view and pair of lists.
pub const max_shadow_tiles = 128;
pub const max_views = 1 + max_shadow_tiles;
pub const main_view: u32 = 0;

/// Main view's three lists and its grass list, then the shadow early region the tiles split and the late region they
/// reuse one after another.
const BatchRegion = enum(u32) { main_early, main_late, main_transparent, main_grass, shadow_early, shadow_late };
const batch_region_count = std.enums.values(BatchRegion).len;
/// Each main list's index is its region's, so the shadow lists start after them.
const main_list_count = @backingInt(BatchRegion.shadow_early);
pub const list_count = main_list_count + 2 * max_shadow_tiles;

/// Lists of the main view: early, late, transparent.
pub fn mainLists() [3]u32 {
    return .{ 0, 1, 2 };
}

/// The main view's grass batches, which the final opaque pass draws. Must equal `grass_list` in meshlet.glsl.
pub const grass_list = @backingInt(BatchRegion.main_grass);

/// Early and late list indices of shadow tile `tile`.
pub fn shadowLists(tile: u32) [2]u32 {
    return .{ main_list_count + 2 * tile, main_list_count + 1 + 2 * tile };
}

pub const cull_buffer_alignment: std.mem.Alignment = .fromByteUnits(256);

/// Head of a frame's device allocation, with the batch regions after. Starts from `initialCounters`.
pub const FrameCounters = extern struct {
    lists: [list_count]ListState,
    stats: Stats = .{},
};

comptime {
    if (@offsetOf(FrameCounters, "stats") % 16 != 0 or @sizeOf(FrameCounters) % 8 != 0) @compileError("FrameCounters breaks the buffer_reference alignment in meshlet.glsl");
    if (@sizeOf(VoxelFrame) % @alignOf(VoxelParams) != 0) @compileError("VoxelFrame misaligns the VoxelParams array that follows it in voxelize.comp");
    if (@sizeOf(Globals) % @alignOf(View) != 0) @compileError("Globals misaligns the View array that follows it in meshlet.glsl");
}

const FrameResources = struct {
    /// `Globals` then `max_views` views. Every workgroup reads them.
    globals: HostMirror = .{},
    /// Device address of the globals' device copy.
    globals_address: u64 = 0,
    readback: []align(cull_buffer_alignment.toByteUnits()) Stats = &.{},
    readback_buffer: vk.Buffer = .null_handle,
    readback_offset: vk.DeviceSize = 0,

    fn free(self: *const FrameResources, memory: *GpuMemory) void {
        self.globals.deinit(memory);
        if (self.readback.len > 0) memory.cpuToGpu().free(self.readback);
    }
};

/// A half-open run of instance slots.
const SlotRange = struct {
    begin: u32,
    end: u32,

    fn merge(self: SlotRange, other: ?SlotRange) SlotRange {
        const o = other orelse return self;
        return .{ .begin = @min(self.begin, o.begin), .end = @max(self.end, o.end) };
    }
};

/// GPU-driven meshlet scene: one instance slot per mesh plus per-frame globals, lists, counters. Frame-thread only.
pub const MeshletScene = struct {
    vk_ctx: *VulkanContext,
    allocator: std.mem.Allocator,
    dev: DeviceProxy,
    memory: *GpuMemory,

    /// CPU-side instances. Shaders read `device_instances`, since every cull and
    /// mesh dispatch reading host memory over PCIe dominated the frame.
    instances: []Instance = &.{},
    /// One host-visible upload source per frame slot. The previous frame may still be copying
    /// from its slot, so the CPU only writes the current slot's staging.
    instance_staging: [VulkanContext.max_frames_in_flight][]align(cull_buffer_alignment.toByteUnits()) Instance = @splat(&.{}),
    device_instances: []align(cull_buffer_alignment.toByteUnits()) Instance = &.{},
    /// Per frame slot, slots written since that slot's last recorded upload.
    dirty_instances: [VulkanContext.max_frames_in_flight]?SlotRange = @splat(null),
    /// The last recorded upload and its frame number. A match at the next upload means that
    /// frame never reached submit, so its range must upload again.
    recorded_upload: ?struct { range: SlotRange, frame: u64 } = null,
    /// Task batches each slot's mesh needs. Their sum plus `voxel_batches` bounds every batch list.
    slot_batches: []u32 = &.{},
    voxel_batches: u32 = 0,
    total_batches: u32 = 0,
    /// Free slots as a stack: pop allocates and append frees. Lowest first so the scene stays dense from 0.
    index_pool: std.ArrayList(u32) = .empty,
    /// One past the highest slot that may hold a live instance.
    max_allocated_index: u32 = 0,

    /// One u32 per slot. Bit `View.visibility_bit` marks that the instance passed that view's last late cull.
    /// A second run of one u32 per slot follows: the frame-start copy, see `shadowHistoryRange`.
    instance_visibility: []align(cull_buffer_alignment.toByteUnits()) u32 = &.{},
    instance_visibility_buffer: vk.Buffer = .null_handle,
    /// Byte offset of `instance_visibility` within its backing VkBuffer.
    instance_visibility_offset: vk.DeviceSize = 0,
    /// The frame number that recorded the visibility buffer's zero-fill, or null while a fresh
    /// buffer holds garbage. The frame number advances only on submit, so a match means that
    /// frame never reached submit and the next frame must record the fill again.
    instance_visibility_clear_frame: ?u64 = null,

    frames: [VulkanContext.max_frames_in_flight]FrameResources = @splat(.{}),
    /// `FrameCounters` then the batch regions, one allocation for every frame slot: frames execute one after another
    /// on the graphics queue, and each frame's reset barrier orders it after the previous frame's reads and writes.
    batch_device: []align(cull_buffer_alignment.toByteUnits()) u8 = &.{},
    /// The VkBuffer backing `batch_device`, and the allocation's byte offset in it.
    batch_buffer: vk.Buffer = .null_handle,
    batch_offset: vk.DeviceSize = 0,
    /// Batches each list region holds.
    batch_capacity: u32,

    pub fn init(self: *MeshletScene, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *GpuMemory, initial_instances: u32, initial_batch_capacity: u32) !void {
        self.* = .{
            .vk_ctx = vk_ctx,
            .allocator = allocator,
            .dev = vk_ctx.dev,
            .memory = memory,
            .batch_capacity = initial_batch_capacity,
        };
        errdefer self.deinit();

        self.index_pool = try .initCapacity(allocator, initial_instances);
        for (0..initial_instances) |i| self.index_pool.appendAssumeCapacity(@intCast(initial_instances - 1 - i));
        self.slot_batches = try allocator.alloc(u32, initial_instances);
        @memset(self.slot_batches, 0);
        try self.allocInstanceBuffers(initial_instances);
        for (&self.frames) |*frame| frame.* = try self.allocFrame();
        try self.replaceBatchDevice(self.batch_capacity);
    }

    pub fn deinit(self: *MeshletScene) void {
        for (&self.frames) |*frame| frame.free(self.memory);
        if (self.batch_device.len > 0) self.memory.gpuOnly().free(self.batch_device);
        self.allocator.free(self.instances);
        self.freeInstanceBuffers();
        self.allocator.free(self.slot_batches);
        self.index_pool.deinit(self.allocator);
    }

    fn freeInstanceBuffers(self: *MeshletScene) void {
        for (self.instance_staging) |staging| if (staging.len > 0) self.memory.cpuToGpu().free(staging);
        if (self.device_instances.len > 0) self.memory.gpuOnly().free(self.device_instances);
        if (self.instance_visibility.len > 0) self.memory.gpuOnly().free(self.instance_visibility);
    }

    fn allocInstanceBuffers(self: *MeshletScene, capacity: usize) !void {
        const instances = try self.allocator.alloc(Instance, capacity);
        errdefer self.allocator.free(instances);
        var staging: [VulkanContext.max_frames_in_flight][]align(cull_buffer_alignment.toByteUnits()) Instance = undefined;
        var staged: usize = 0;
        errdefer for (staging[0..staged]) |slice| self.memory.cpuToGpu().free(slice);
        for (&staging) |*slice| {
            slice.* = try self.memory.cpuToGpu().alignedAlloc(Instance, cull_buffer_alignment, capacity);
            staged += 1;
        }
        const device_instances = try self.memory.gpuOnly().alignedAlloc(Instance, cull_buffer_alignment, capacity);
        errdefer self.memory.gpuOnly().free(device_instances);
        const visibility = try self.memory.gpuOnly().alignedAlloc(u32, cull_buffer_alignment, 2 * capacity);
        // Only the tail lacks initialization. The copy below overwrites the prefix wholesale.
        @memset(instances[self.instances.len..], .inactive);
        @memcpy(instances[0..self.instances.len], self.instances);
        self.allocator.free(self.instances);
        self.freeInstanceBuffers();

        self.instances = instances;
        self.instance_staging = staging;
        self.device_instances = device_instances;
        // The fresh device copy holds garbage, so the next upload covers every slot.
        self.dirty_instances = @splat(.{ .begin = 0, .end = @intCast(capacity) });
        self.recorded_upload = null;
        self.instance_visibility = visibility;
        const visibility_info = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, visibility.ptr);
        self.instance_visibility_buffer = visibility_info.buffer;
        self.instance_visibility_offset = visibility_info.offset;
        self.instance_visibility_clear_frame = null;
    }

    /// Byte offset and size, within `instance_visibility_buffer`, of the frame-start copy of the
    /// visibility words. Shadow late culls read it to tell what their early pass drew.
    pub fn shadowHistoryRange(self: *const MeshletScene) struct { offset: vk.DeviceSize, size: vk.DeviceSize } {
        const size = @as(vk.DeviceSize, self.instances.len) * @sizeOf(u32);
        return .{ .offset = self.instance_visibility_offset + size, .size = size };
    }

    /// Swaps in a shared batch allocation holding `batch_capacity` batches per region and frees the old one, which
    /// no submitted frame may still read.
    fn replaceBatchDevice(self: *MeshletScene, batch_capacity: u32) !void {
        const device = try self.memory.gpuOnly().alignedAlloc(u8, cull_buffer_alignment, @sizeOf(FrameCounters) + @as(usize, batch_capacity) * batch_region_count * @sizeOf([2]u32));
        if (self.batch_device.len > 0) self.memory.gpuOnly().free(self.batch_device);
        self.batch_device = device;
        const device_info = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, device.ptr);
        self.batch_buffer = device_info.buffer;
        self.batch_offset = device_info.offset;
    }

    fn allocFrame(self: *MeshletScene) !FrameResources {
        var frame: FrameResources = .{};
        errdefer frame.free(self.memory);
        frame.globals = try .init(self.memory, @sizeOf(Globals) + max_views * @sizeOf(View));
        frame.globals_address = frame.globals.deviceAddress(self.memory, self.dev);
        frame.readback = try self.memory.cpuToGpu().alignedAlloc(Stats, cull_buffer_alignment, 1);
        frame.readback[0] = .{};
        const readback_info = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, frame.readback.ptr);
        frame.readback_buffer = readback_info.buffer;
        frame.readback_offset = readback_info.offset;
        return frame;
    }

    pub fn frameResources(self: *const MeshletScene, frame_idx: u32) *const FrameResources {
        return &self.frames[frame_idx];
    }

    pub fn allocIndex(self: *MeshletScene) !u32 {
        const index = while (true) {
            if (self.index_pool.pop()) |idx| break idx;
            try self.growInstances();
        };
        self.max_allocated_index = @max(self.max_allocated_index, index + 1);
        return index;
    }

    /// Moves a published slot's origin, as a new scene anchor needs (`Instance.origin_scale`).
    pub fn setInstanceOrigin(self: *MeshletScene, gpu_index: u32, origin: @Vector(3, f32)) void {
        self.instances[gpu_index].origin_scale[0..3].* = origin;
        self.markSlotDirty(gpu_index);
    }

    /// Publishes `mesh` in its slot at the given anchor-relative chunk origin and block scale.
    pub fn writeInstance(self: *MeshletScene, mesh: MeshBuffer, transparent: bool, origin: @Vector(3, f32), scale: f32) void {
        std.debug.assert(mesh.byte_offset % @sizeOf(u32) == 0);
        self.instances[mesh.gpu_index] = .{
            .origin_scale = .{ origin[0], origin[1], origin[2], scale },
            .data_word = @intCast(mesh.byte_offset / @sizeOf(u32)),
            .meshlet_count = mesh.group_ends[meshlet.group_count - 1],
            .flags = .{ .transparent = transparent },
            .group_ends = Instance.packGroupEnds(mesh.group_ends),
        };
        self.markSlotDirty(mesh.gpu_index);
        self.setSlotBatches(mesh.gpu_index, mesh.batchCount());
    }

    /// Activates a slot for a voxelized object. voxelize.comp writes the whole device instance for its brick before
    /// the first cull, so activation only updates the CPU bookkeeping and uploads nothing: a nonzero meshlet count
    /// (`tryShrinkMaxAllocatedIndex` reads it) plus one partial batch per direction. `reserveVoxelBatches` covers the
    /// meshlets themselves.
    pub fn activateVoxelInstance(self: *MeshletScene, gpu_index: u32) void {
        const instance = &self.instances[gpu_index];
        instance.* = .inactive;
        instance.meshlet_count = voxel_brick_max_meshlets;
        instance.flags.dynamic = true;
        // A release may have shrunk the bound past this slot while it was inactive.
        self.max_allocated_index = @max(self.max_allocated_index, gpu_index + 1);
        self.setSlotBatches(gpu_index, meshlet.direction_count);
    }

    /// Reserves batches for every full batch of voxelized meshlets a frame can draw. The voxel meshlet pool bounds
    /// those meshlets, so the reserve follows the pool instead of each brick's worst case.
    pub fn reserveVoxelBatches(self: *MeshletScene, batches: u32) void {
        self.total_batches = self.total_batches - self.voxel_batches + batches;
        self.voxel_batches = batches;
    }

    /// Deactivates a slot without freeing its index (retirement happens later).
    pub fn markInactive(self: *MeshletScene, gpu_index: u32) void {
        self.instances[gpu_index].meshlet_count = 0;
        self.markSlotDirty(gpu_index);
        self.setSlotBatches(gpu_index, 0);
    }

    fn markSlotDirty(self: *MeshletScene, gpu_index: u32) void {
        for (&self.dirty_instances) |*dirty| dirty.* = (SlotRange{ .begin = gpu_index, .end = gpu_index + 1 }).merge(dirty.*);
    }

    /// Records the copy of this frame's globals and its first `view_count` views into the device
    /// copy the shaders read. The views past them are unwritten and unread this frame.
    pub fn recordGlobalsUpload(self: *MeshletScene, cmd: vk.CommandBuffer, frame_idx: u32, view_count: u32) void {
        std.debug.assert(view_count <= max_views);
        self.frames[frame_idx].globals.recordPrefixUpload(self.memory, self.dev, cmd, @sizeOf(Globals) + @as(usize, view_count) * @sizeOf(View));
    }

    /// Records the copy of every slot written since this frame slot's last submitted upload into
    /// the device instances, staged through the slot's own host buffer. Call it with barriers
    /// ordering it after the previous frame's reads and before this frame's culls.
    pub fn recordInstanceUpload(self: *MeshletScene, cmd: vk.CommandBuffer, frame_idx: u32) void {
        const frame_number = self.vk_ctx.frame_number.load(.acquire);
        const dirty = &self.dirty_instances[frame_idx];
        // An unsubmitted frame keeps its number and frame slot, so its range merges back here.
        if (self.recorded_upload) |upload| {
            if (upload.frame == frame_number) dirty.* = upload.range.merge(dirty.*);
        }
        self.recorded_upload = null;
        const range = dirty.* orelse return;
        dirty.* = null;
        self.recorded_upload = .{ .range = range, .frame = frame_number };

        const staging = self.instance_staging[frame_idx];
        @memcpy(staging[range.begin..range.end], self.instances[range.begin..range.end]);
        const src = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, staging.ptr);
        const dst = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, self.device_instances.ptr);
        const first: vk.DeviceSize = @as(vk.DeviceSize, range.begin) * @sizeOf(Instance);
        const copy: vk.BufferCopy = .{ .src_offset = src.offset + first, .dst_offset = dst.offset + first, .size = @as(vk.DeviceSize, range.end - range.begin) * @sizeOf(Instance) };
        self.dev.cmdCopyBuffer(cmd, src.buffer, dst.buffer, (&copy)[0..1]);
    }

    pub fn releaseInstance(self: *MeshletScene, gpu_index: u32) void {
        self.markInactive(gpu_index);
        self.index_pool.appendAssumeCapacity(gpu_index);
        self.tryShrinkMaxAllocatedIndex(gpu_index);
    }

    fn setSlotBatches(self: *MeshletScene, gpu_index: u32, batches: u32) void {
        self.total_batches = self.total_batches - self.slot_batches[gpu_index] + batches;
        self.slot_batches[gpu_index] = batches;
    }

    /// Grows the shared batch regions so a list holds every live batch. Frame-thread only.
    pub fn ensureBatchCapacity(self: *MeshletScene) !void {
        if (self.total_batches <= self.batch_capacity) return;
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "growBatchCapacity" });
        defer zone.end();
        var new_capacity = self.batch_capacity;
        while (new_capacity < self.total_batches) new_capacity = try std.math.mul(u32, new_capacity, 2);
        std.log.info("MeshletScene: growing batch capacity from {d} to {d}", .{ self.batch_capacity, new_capacity });

        // Only submitted frames read the batch regions.
        try self.vk_ctx.waitSubmittedFrames();
        try self.replaceBatchDevice(new_capacity);
        self.batch_capacity = new_capacity;
    }

    fn growInstances(self: *MeshletScene) !void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "growInstances" });
        defer zone.end();
        const new_capacity = self.instances.len * 2;
        std.log.info("MeshletScene: growing instances from {d} to {d}", .{ self.instances.len, new_capacity });

        // Growth runs on the frame thread before it records, so nothing reads the old buffers.
        try self.vk_ctx.waitSubmittedFrames();

        // Each step leaves a consistent scene: the pool hands slots out only once both arrays cover them.
        const old_capacity = self.instances.len;
        try self.allocInstanceBuffers(new_capacity);
        self.slot_batches = try self.allocator.realloc(self.slot_batches, new_capacity);
        @memset(self.slot_batches[old_capacity..], 0);
        try self.index_pool.ensureTotalCapacity(self.allocator, new_capacity);
        // The pool pops from the end, so push descending to hand out the lowest new index first.
        var index = new_capacity;
        while (index > old_capacity) {
            index -= 1;
            self.index_pool.appendAssumeCapacity(@intCast(index));
        }
    }

    fn tryShrinkMaxAllocatedIndex(self: *MeshletScene, freed_gpu_index: u32) void {
        if (freed_gpu_index + 1 < self.max_allocated_index) return;

        var new_max: u32 = freed_gpu_index;
        while (new_max > 0 and self.instances[new_max - 1].meshlet_count == 0) new_max -= 1;

        self.max_allocated_index = new_max;
    }

    /// Writes this frame's globals. `faces_address` is the face buffer's device address.
    /// What `writeGlobals` takes from outside the scene.
    pub const GlobalsInputs = struct {
        /// The face buffer's device address.
        faces: u64,
        voxel: VoxelAddresses,
        debug_flags: Globals.DebugFlags,
        materials: u64,
        sky: u64,
        water: WaterParams,
        grass: GrassParams,
        clouds: CloudParams,
    };

    pub fn writeGlobals(self: *MeshletScene, frame_idx: u32, inputs: GlobalsInputs) void {
        const frame = &self.frames[frame_idx];
        // Both addresses come from the buffer handles, so no stored copy can go stale.
        const device_address = bufferAddress(self.dev, self.batch_buffer) + self.batch_offset;
        const visibility_address = bufferAddress(self.dev, self.instance_visibility_buffer);
        const globals: Globals = .{
            .instances = self.memory.deviceAddress(self.dev, .gpu_only, self.device_instances.ptr),
            .instance_visibility = visibility_address + self.instance_visibility_offset,
            .shadow_history = visibility_address + self.shadowHistoryRange().offset,
            .faces = inputs.faces,
            .batches = device_address + @sizeOf(FrameCounters),
            .lists = device_address + @offsetOf(FrameCounters, "lists"),
            .stats = device_address + @offsetOf(FrameCounters, "stats"),
            .instance_count = self.max_allocated_index,
            .debug_flags = inputs.debug_flags,
            .dynamic_faces = inputs.voxel.faces,
            .voxel_frame = inputs.voxel.frame,
            .materials = inputs.materials,
            .sky = inputs.sky,
            .water = inputs.water,
            .grass = inputs.grass,
            .clouds = inputs.clouds,
        };
        @memcpy(frame.globals.host[0..@sizeOf(Globals)], std.mem.asBytes(&globals));
    }

    pub fn writeView(self: *MeshletScene, frame_idx: u32, view_index: u32, view: View) void {
        std.debug.assert(view_index < max_views);
        const offset = @sizeOf(Globals) + @as(usize, view_index) * @sizeOf(View);
        @memcpy(self.frames[frame_idx].globals.host[offset..][0..@sizeOf(View)], std.mem.asBytes(&view));
    }

    /// Zero counters and every list empty, each pointing at its batch region. The frame's
    /// `shadow_tiles` split the shadow early region, since one dispatch culls them all.
    /// An overflowing early list only moves its draws to the late pass.
    pub fn initialCounters(self: *const MeshletScene, shadow_tiles: u32) FrameCounters {
        var counters: FrameCounters = .{ .lists = undefined };
        for (&counters.lists, 0..) |*list, index| {
            const region: BatchRegion = if (index < main_list_count)
                @fromBackingInt(@intCast(index))
            else if ((index - main_list_count) % 2 == 0) .shadow_early else .shadow_late;
            list.* = .{ .base = @backingInt(region) * self.batch_capacity, .capacity = self.batch_capacity };
        }
        const early_capacity = self.batch_capacity / @max(shadow_tiles, 1);
        for (0..@min(shadow_tiles, max_shadow_tiles)) |tile| {
            const list = &counters.lists[shadowLists(@intCast(tile))[0]];
            list.base += @as(u32, @intCast(tile)) * early_capacity;
            list.capacity = early_capacity;
        }
        return counters;
    }

    /// The counters this frame slot copied back on its last submission.
    pub fn readStats(self: *const MeshletScene, frame_idx: u32) Stats {
        return self.frames[frame_idx].readback[0];
    }
};

test {
    std.testing.refAllDecls(@This());
}

/// A 1 MiB region allocator over a fake buffer handle, backed by `gpa`.
fn testRegionAllocator(gpa: std.mem.Allocator) !GpuRegionAllocator {
    return .init(gpa, try gpa.alignedAlloc(u8, buf_align, 1024 * 1024), @fromBackingInt(@intCast(1)), 0);
}

fn stagingOffset(ring: *const StagingRing, slice: []const u8) vk.DeviceSize {
    return @intCast(@intFromPtr(slice.ptr) - @intFromPtr(ring.mapping.ptr));
}

test "GpuRegionAllocator merges freed regions and keeps the newest safe_graphics" {
    const io = std.testing.io;

    {
        var allocator = try testRegionAllocator(std.testing.allocator);
        defer allocator.deinit(std.testing.allocator);

        var regions: [4]GpuRegionAllocator.FreedRegion = .{
            .{ .offset = 3 * 64, .length = 64, .safe_graphics = 3 },
            .{ .offset = 0, .length = 64, .safe_graphics = 1 },
            .{ .offset = 64, .length = 64, .safe_graphics = 2 },
            .{ .offset = 2 * 64, .length = 64 },
        };
        allocator.freeRegions(io, &regions);
        try std.testing.expectEqual(@as(usize, 1), allocator.free_regions.items.len);
        try std.testing.expectEqual(@as(vk.DeviceSize, 0), allocator.free_regions.items[0].offset);
        try std.testing.expectEqual(@as(vk.DeviceSize, 4 * 64), allocator.free_regions.items[0].length);
        try std.testing.expectEqual(@as(u64, 3), allocator.free_regions.items[0].safe_graphics);
    }

    {
        var allocator = try testRegionAllocator(std.testing.allocator);
        defer allocator.deinit(std.testing.allocator);

        const fresh = allocator.allocRegion(io, 64).?;
        try std.testing.expectEqual(@as(u64, 0), fresh.safe_graphics);

        allocator.freeRegion(io, fresh.offset, 64, 42);
        const reused = allocator.allocRegion(io, 64).?;
        try std.testing.expectEqual(@as(u64, 42), reused.safe_graphics);

        allocator.freeRegion(io, fresh.offset, 32, 7);
        allocator.freeRegion(io, fresh.offset + 32, 32, 13);
        const merged = allocator.allocRegion(io, 64).?;
        try std.testing.expectEqual(@as(u64, 13), merged.safe_graphics);
    }

    {
        var allocator = try testRegionAllocator(std.testing.allocator);
        defer allocator.deinit(std.testing.allocator);

        const a = allocator.allocRegion(io, 64).?;
        const b = allocator.allocRegion(io, 64).?;
        const c = allocator.allocRegion(io, 64).?;
        // Free out of order: the list must stay sorted so all three merge.
        allocator.freeRegion(io, b.offset, 64, 2);
        allocator.freeRegion(io, c.offset, 64, 3);
        allocator.freeRegion(io, a.offset, 64, 1);
        const merged = allocator.allocRegion(io, 192).?;
        try std.testing.expectEqual(a.offset, merged.offset);
        try std.testing.expectEqual(@as(u64, 3), merged.safe_graphics);
    }
}

test "GpuRegionAllocator best-fit takes the tightest gap" {
    const io = std.testing.io;

    {
        var allocator = try testRegionAllocator(std.testing.allocator);
        defer allocator.deinit(std.testing.allocator);

        // Two unequal gaps kept apart by live regions: 64 bytes at 64 and 128 bytes at 192.
        _ = allocator.allocRegion(io, 64).?;
        const small = allocator.allocRegion(io, 64).?;
        _ = allocator.allocRegion(io, 64).?;
        const big = allocator.allocRegion(io, 128).?;
        _ = allocator.allocRegion(io, 64).?;
        allocator.freeRegion(io, small.offset, 64, 0);
        allocator.freeRegion(io, big.offset, 128, 0);

        // Both gaps fit 32. Best-fit must take the smaller one, not the first.
        try std.testing.expectEqual(small.offset, allocator.allocRegion(io, 32).?.offset);
        try std.testing.expectEqual(big.offset, allocator.allocRegion(io, 100).?.offset);
    }

    {
        var allocator = try testRegionAllocator(std.testing.allocator);
        defer allocator.deinit(std.testing.allocator);

        _ = allocator.allocRegion(io, 64).?;
        const large = allocator.allocRegion(io, 128).?;
        _ = allocator.allocRegion(io, 64).?;
        const exact = allocator.allocRegion(io, 64).?;
        _ = allocator.allocRegion(io, 64).?;
        allocator.freeRegion(io, large.offset, 128, 0);
        allocator.freeRegion(io, exact.offset, 64, 0);

        // The exact 64-byte gap is later in the list than the 128-byte one and must win.
        try std.testing.expectEqual(exact.offset, allocator.allocRegion(io, 64).?.offset);
    }
}

test "initialCounters point every list at its region" {
    var scene: MeshletScene = undefined;
    scene.batch_capacity = 100;
    const lists = scene.initialCounters(4).lists;
    for (mainLists(), [3]u32{ 0, 100, 200 }) |list, base| try std.testing.expectEqual(base, lists[list].base);
    try std.testing.expectEqual(@as(u32, 300), lists[grass_list].base);
    const tile_lists = shadowLists(3);
    try std.testing.expectEqual(@as(u32, 475), lists[tile_lists[0]].base);
    try std.testing.expectEqual(@as(u32, 25), lists[tile_lists[0]].capacity);
    try std.testing.expectEqual(@as(u32, 500), lists[tile_lists[1]].base);
}

test "GpuRegionAllocator grow ignores a stale slice" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var allocator = try testRegionAllocator(gpa);
    defer allocator.deinit(gpa);

    for (0..2) |_| {
        const new_slice = try gpa.alignedAlloc(u8, buf_align, try allocator.nextCapacity(io));
        gpa.free(allocator.grow(io, new_slice, @fromBackingInt(@intCast(1)), 0).?.old_slice);
    }
    // A slice no larger than the current buffer means another thread already grew it.
    const stale_slice = try gpa.alignedAlloc(u8, buf_align, allocator.buffer_slice.len);
    defer gpa.free(stale_slice);
    try std.testing.expect(allocator.grow(io, stale_slice, @fromBackingInt(@intCast(1)), 0) == null);
}

fn stagingRingAlloc(gpa: std.mem.Allocator) !void {
    var ring = try StagingRing.init(gpa, gpa, 1024);
    defer ring.deinit(gpa);
    // The entry bookkeeping allocation must propagate OutOfMemory instead of reporting a full ring.
    try std.testing.expect(try ring.alloc(std.testing.io, 8) != null);
}

fn stagingRingAllocPair(gpa: std.mem.Allocator) !void {
    var ring = try StagingRing.init(gpa, gpa, 1024);
    defer ring.deinit(gpa);
    // The entry reservation must propagate OutOfMemory before the ring changes.
    try std.testing.expect(try ring.allocPair(std.testing.io, .{ 8, 8 }) != null);
}

test "StagingRing checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, stagingRingAlloc, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, stagingRingAllocPair, .{});
}

test "StagingRing allocPair atomicity" {
    const io = std.testing.io;
    var ring = try StagingRing.init(std.testing.allocator, std.testing.allocator, 1024);
    defer ring.deinit(std.testing.allocator);

    const empty = (try ring.allocPair(io, .{ 0, 0 })).?;
    try std.testing.expectEqual(null, empty[0]);
    try std.testing.expectEqual(null, empty[1]);

    const pair = (try ring.allocPair(io, .{ 8, 16 })).?;
    try std.testing.expectEqual(8, pair[0].?.len);
    try std.testing.expectEqual(16, pair[1].?.len);

    // The ring refuses a pair that does not fit as a whole and consumes nothing.
    try std.testing.expectEqual(null, try ring.allocPair(io, .{ 512, 512 }));

    ring.bind(io, pair[0].?, 1);
    ring.bind(io, pair[1].?, 1);
    ring.retire(io, 1);
    const big = (try ring.allocPair(io, .{ 512, 512 })).?;
    try std.testing.expect(big[0] != null and big[1] != null);

    // A pair larger than the whole ring fails loudly instead of spinning forever.
    try std.testing.expectError(error.StagingTooLarge, ring.allocPair(io, .{ 1024, 1024 }));
}

test "StagingRing split gap boundary and degenerate full" {
    const io = std.testing.io;
    var ring = try StagingRing.init(std.testing.allocator, std.testing.allocator, 1024);
    defer ring.deinit(std.testing.allocator);

    const a = (try ring.alloc(io, 256)).?;
    const b = (try ring.alloc(io, 256)).?;
    const c = (try ring.alloc(io, 256)).?;
    const d = (try ring.alloc(io, 256)).?;
    try std.testing.expectEqual(@as(vk.DeviceSize, 0), stagingOffset(&ring, a));
    try std.testing.expectEqual(@as(vk.DeviceSize, 256), stagingOffset(&ring, b));
    try std.testing.expectEqual(@as(vk.DeviceSize, 512), stagingOffset(&ring, c));
    try std.testing.expectEqual(@as(vk.DeviceSize, 768), stagingOffset(&ring, d));
    @memset(a, 0xaa);
    @memset(b, 0xbb);
    @memset(c, 0xcc);
    @memset(d, 0xdd);

    // Contiguous full: head ran to the end with tail at 0, so anything wraps past the tail.
    try std.testing.expect((try ring.alloc(io, 1)) == null);

    ring.bind(io, a, 1);
    ring.bind(io, b, 1);
    ring.retire(io, 1);

    // Contiguous wrap refusal: 513 aligns to 768, which does not fit the [0, 512) prefix.
    try std.testing.expect((try ring.alloc(io, 513)) == null);

    // Contiguous wrap prefix fit: 256 fits the prefix and wraps to 0, leaving a split ring.
    const e = (try ring.alloc(io, 256)).?;
    try std.testing.expectEqual(@as(vk.DeviceSize, 0), stagingOffset(&ring, e));
    @memset(e, 0xee);

    // Split gap is exactly [256, 512): 257 aligns to 512 and the ring refuses it ...
    try std.testing.expect((try ring.alloc(io, 257)) == null);

    // ... while 256 fits exactly and fills the ring to head == tail with live entries.
    const f = (try ring.alloc(io, 256)).?;
    try std.testing.expectEqual(@as(vk.DeviceSize, 256), stagingOffset(&ring, f));
    @memset(f, 0xff);

    // Degenerate full: head == tail with live entries refuses 1 byte. A misclassification would overwrite c.
    try std.testing.expect((try ring.alloc(io, 1)) == null);
    try std.testing.expect((try ring.allocPair(io, .{ 8, 8 })) == null);

    // The wrap and gap fill only reused retired bytes. Live slices are intact.
    try std.testing.expect(c[0] == 0xcc and d[0] == 0xdd and e[0] == 0xee and f[0] == 0xff);
}
