const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../VulkanContext.zig").VulkanContext;
const meshlet = @import("../meshlet.zig");
const core = @import("core.zig");

/// Free list of candidate slots. Owned by the frame thread, like the candidate buffer.
const IndexPool = struct {
    free_indices: []u32,
    head: u32,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) !IndexPool {
        const indices = try allocator.alloc(u32, capacity);
        for (indices, 0..) |*val, i| val.* = @intCast(capacity - 1 - i);
        return .{ .free_indices = indices, .head = capacity };
    }

    pub fn deinit(self: *IndexPool, allocator: std.mem.Allocator) void {
        allocator.free(self.free_indices);
    }

    pub fn allocIndex(self: *IndexPool) ?u32 {
        if (self.head == 0) return null;
        self.head -= 1;
        return self.free_indices[self.head];
    }

    pub fn freeIndex(self: *IndexPool, index: u32) void {
        std.debug.assert(self.head < self.free_indices.len);
        self.free_indices[self.head] = index;
        self.head += 1;
    }

    pub fn grow(self: *IndexPool, allocator: std.mem.Allocator, new_capacity: u32) !void {
        const old_capacity = @as(u32, @intCast(self.free_indices.len));
        if (new_capacity <= old_capacity) return;
        const added = new_capacity - old_capacity;
        self.free_indices = try allocator.realloc(self.free_indices, new_capacity);
        for (self.free_indices[self.head .. self.head + added], old_capacity..) |*val, i| val.* = @intCast(i);
        self.head += added;
    }
};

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

    /// Allocates a staging slice, or null when the ring is full. The allocation
    /// failure of the entry bookkeeping is reported so callers do not mistake it
    /// for a full ring and spin.
    pub fn alloc(self: *StagingRing, io: std.Io, size: vk.DeviceSize) !?[]u8 {
        const result = try self.allocPair(io, .{ size, 0 });
        return if (result) |pair| pair[0] else null;
    }

    /// Reserves slices for both sizes as one atomic operation: either every nonzero
    /// size gets a slice or the ring is left untouched and null is returned. A size
    /// of zero yields null in that slot. Allocating both at once removes the
    /// hold-and-wait where an unbound slice blocks FIFO retirement while its owner
    /// waits for ring space that can never free past it.
    pub fn allocPair(self: *StagingRing, io: std.Io, sizes: [2]vk.DeviceSize) !?[2]?[]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var total: vk.DeviceSize = 0;
        for (sizes) |size| total += std.mem.alignForward(vk.DeviceSize, size, transfer_alignment);
        // A pair that cannot fit even in an empty ring would spin forever in the
        // caller's retry loop; fail loudly instead.
        if (total > self.mapping.len) return error.StagingTooLarge;

        var wraps = false;
        if (self.entries.items.len > 0) {
            // FIFO retirement guarantees entries[0] is the tail while any bytes are live.
            const tail_offset: vk.DeviceSize = @intCast(@intFromPtr(self.entries.items[0].ptr) - @intFromPtr(self.mapping.ptr));
            std.debug.assert(tail_offset <= self.mapping.len);
            // Ring occupancy truth table (FIFO: tail is entries[0], head is the bump cursor):
            // | state                                 | live set              | free set                |
            // | empty (no entries)                    | {}                    | [head, len)             |
            // | contiguous (tail < head)              | [tail, head)          | [head, len) + [0, tail) |
            // | split (head < tail)                   | [tail, len)+[0, head) | [head, tail)            |
            // | degenerate full (head == tail, live)  | whole ring            | {} (zero gap)           |
            // Equality MUST take the split branch: head == tail with live entries
            // means full, so the gap is zero and any nonzero total returns null
            // instead of wrapping to 0 and overwriting the tail mid-transfer.
            if (self.head <= tail_offset) {
                // Split (or degenerate full): live set is [tail,len)+[0,head); the prefix
                // is occupied so only the [head,tail) gap is free. NEVER wrap here.
                if (total > tail_offset - self.head) return null;
            } else {
                wraps = self.head + total > self.mapping.len;
                if (wraps and total > tail_offset) return null;
                // The wrap target [0, total) must stay inside the free prefix [0, tail).
                if (wraps) std.debug.assert(total <= tail_offset);
            }
        } else {
            wraps = self.head + total > self.mapping.len;
        }

        var entry_count: usize = 0;
        for (sizes) |size| {
            if (size != 0) entry_count += 1;
        }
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
        for (self.entries.items, 0..) |entry, i| {
            if (entry.ptr == slice.ptr) return i;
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
            // Cancelled the tail entry: retract head so its space is
            // immediately reusable instead of stranded until wrap-around.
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
    /// Graphics timeline value at which every frame that could read this region has
    /// completed. A transfer reusing this region must wait until graphics passes it.
    safe_graphics: u64,
};

pub const GrowInfo = struct {
    old_slice: []align(buf_align.toByteUnits()) u8,
    old_buffer: vk.Buffer,
    old_buffer_offset: vk.DeviceSize,
    old_used: vk.DeviceSize,
};

pub const GpuRegionAllocator = struct {
    pub const AllocResult = struct {
        offset: vk.DeviceSize,
        buffer: vk.Buffer,
        buffer_offset: vk.DeviceSize,
        /// 0 for a fresh (never-read) region; the free-time graphics value for a reused one.
        safe_graphics: u64,
    };

    /// What the frame thread binds and barriers, read as one snapshot by `binding`.
    pub const Binding = struct { buffer: vk.Buffer, offset: vk.DeviceSize, used: vk.DeviceSize };

    buffer_slice: []align(buf_align.toByteUnits()) u8,
    // Atomic so the frame thread reads them without taking the allocator mutex. `grow`
    // brackets the buffer swap with odd and even `binding_seq` values (a seqlock).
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
        // Release pairs with `binding`: a reader that sees a size grown into a new
        // buffer also sees that grow's `binding_seq` change and retries.
        self.used.store(new_used, .release);
        return .{ .offset = current_used, .buffer = buffer, .buffer_offset = buffer_offset, .safe_graphics = 0 };
    }

    /// A consistent buffer, offset, and used size. Lock-free so the frame thread never
    /// waits on allocation; it retries only while a grow is swapping the buffer.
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
        // Best-fit: reuse the smallest gap that holds the request, so small
        // meshes stop stranding large gaps at the head of the list.
        var best: ?usize = null;
        var best_len: vk.DeviceSize = std.math.maxInt(vk.DeviceSize);
        for (self.free_regions.items, 0..) |region, i| {
            if (region.length < length or region.length >= best_len) continue;
            best = i;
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

        // Sorted by offset, so the insert point is a binary search and only the
        // two neighbors can overlap the freed range.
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
        if (merge_index > 0 and self.free_regions.items[merge_index - 1].offset + self.free_regions.items[merge_index - 1].length == self.free_regions.items[merge_index].offset) {
            mergeRegions(&self.free_regions, merge_index - 1);
            merge_index -= 1;
        }
        if (merge_index + 1 < self.free_regions.items.len and self.free_regions.items[merge_index].offset + self.free_regions.items[merge_index].length == self.free_regions.items[merge_index + 1].offset) {
            mergeRegions(&self.free_regions, merge_index);
        }
    }

    /// Folds `regions.items[index + 1]` into `regions.items[index]`, keeping the
    /// later safe-graphics value. Caller proves the pair is adjacent.
    fn mergeRegions(regions: *std.ArrayList(Region), index: usize) void {
        regions.items[index].safe_graphics = @max(regions.items[index].safe_graphics, regions.items[index + 1].safe_graphics);
        regions.items[index].length += regions.items[index + 1].length;
        _ = regions.orderedRemove(index + 1);
    }

    /// The buffer size the next `grow` needs: double the current one.
    pub fn nextCapacity(self: *GpuRegionAllocator, io: std.Io) !vk.DeviceSize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return std.math.mul(vk.DeviceSize, self.buffer_slice.len, 2) catch error.OutOfMemory;
    }

    /// Swaps in `new_slice`, backed by `buffer` at `buffer_offset`, which the caller allocates
    /// outside its locks because device allocation is slow. Returns null when the buffer
    /// already reached that size.
    pub fn grow(self: *GpuRegionAllocator, io: std.Io, new_slice: []align(buf_align.toByteUnits()) u8, buffer: vk.Buffer, buffer_offset: vk.DeviceSize) ?GrowInfo {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (new_slice.len <= self.buffer_slice.len) return null;
        log.info("growing from {d} MB to {d} MB", .{
            self.buffer_slice.len / (1024 * 1024),
            new_slice.len / (1024 * 1024),
        });

        const old_info: GrowInfo = .{
            .old_slice = self.buffer_slice,
            .old_buffer = self.buffer.load(.monotonic),
            .old_buffer_offset = self.buffer_offset.load(.monotonic),
            .old_used = self.used.load(.monotonic),
        };

        self.buffer_slice = new_slice;
        // Freed regions stay reusable: the caller copies [0, used) into the new buffer,
        // so their offsets remain valid.
        const seq = self.binding_seq.load(.monotonic);
        self.binding_seq.store(seq +% 1, .monotonic);
        self.buffer_offset.store(buffer_offset, .release);
        self.buffer.store(buffer, .release);
        self.binding_seq.store(seq +% 2, .release);

        log.info("grew to {d} MB", .{self.buffer_slice.len / (1024 * 1024)});

        return old_info;
    }
};

const reservoir_size = 512;

pub const CommandPoolReservoir = struct {
    pools: [reservoir_size]vk.CommandPool = undefined,
    cmds: [reservoir_size]vk.CommandBuffer = undefined,
    used: [reservoir_size]std.atomic.Value(bool) = @splat(std.atomic.Value(bool).init(false)),
    /// Number of created pools; only `pools[0..count]` are valid.
    count: usize = 0,

    pub const Borrowed = struct { pool: vk.CommandPool, cmd: vk.CommandBuffer };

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
        for (self.pools[0..self.count], self.cmds[0..self.count], 0..) |pool, cmd, i| {
            if (self.used[i].cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                return .{ .pool = pool, .cmd = cmd };
            }
        }
        return null;
    }

    pub fn returnPool(self: *CommandPoolReservoir, dev: DeviceProxy, pool: vk.CommandPool) void {
        dev.resetCommandPool(pool, .{}) catch {
            @panic("CommandPoolReservoir.returnPool: resetCommandPool failed - command pool is now unusable");
        };
        for (self.pools[0..self.count], 0..) |p, i| {
            if (p == pool) {
                self.used[i].store(false, .release);
                break;
            }
        }
    }
};

/// Shared GPU allocation pools: device-local and host-visible GPU-visible memory,
/// each wrapped in a SafeAllocator backed by one VulkanBackingAllocator.
pub const GpuMemory = struct {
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

        self.gpu_only_gpa = .init(self.backing_allocator.allocator(.gpu_only), .{});
        errdefer _ = self.gpu_only_gpa.deinit();

        self.cpu_to_gpu_gpa = .init(self.backing_allocator.allocator(.cpu_to_gpu), .{});
        errdefer _ = self.cpu_to_gpu_gpa.deinit();
    }

    pub fn deinit(self: *GpuMemory) void {
        _ = self.gpu_only_gpa.deinit();
        _ = self.cpu_to_gpu_gpa.deinit();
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

pub fn bufferAddress(dev: DeviceProxy, buffer: vk.Buffer) u64 {
    return dev.getBufferDeviceAddress(&.{ .buffer = buffer });
}

pub const max_batch = 512;

/// Upper bound on the transfer back-pressure waits. These waits are satisfied by
/// already-submitted GPU work in normal operation; a timeout means the GPU is
/// stalled and must be reported instead of hanging silently.
pub const transfer_wait_timeout_ns: u64 = 5 * std.time.ns_per_s;

/// One uploaded meshlet mesh (see meshlet.zig) in the shared face buffer.
pub const MeshBuffer = struct {
    /// Byte offset of the mesh's region in the face buffer; a multiple of 4.
    byte_offset: vk.DeviceSize,
    byte_count: vk.DeviceSize,
    meshlet_count: u32,
    direction_ends: [meshlet.direction_count]u16,
    gpu_index: u32,

    /// Task batches the mesh needs when every direction is visible.
    pub fn batchCount(self: MeshBuffer) u32 {
        var count: u32 = 0;
        var start: u32 = 0;
        for (self.direction_ends) |end| {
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

/// Waits for a timeline semaphore to reach `value`, or times out. Returns the raw
/// Vulkan wait result so callers can distinguish completion from a stall.
fn waitTimelineValue(dev: DeviceProxy, semaphore: vk.Semaphore, value: u64, timeout: u64) !vk.Result {
    return dev.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = (&semaphore)[0..1],
        .p_values = (&value)[0..1],
    }, timeout);
}

/// Async transfer-queue upload pipeline for instanced geometry. Owns the staging ring,
/// the shared GPU face buffer, the command pool reservoir, and the transfer submission
/// machinery (timeline semaphores, queue mutex, growth of the face buffer).
pub const MeshUploader = struct {
    vk_ctx: *VulkanContext,
    allocator: std.mem.Allocator,
    dev: DeviceProxy,
    memory: *GpuMemory,
    single_time: *core.SingleTime,

    staging_ring: StagingRing,
    region_allocator: GpuRegionAllocator,
    pool_reservoir: CommandPoolReservoir = .{},
    retired_face_buffers: std.ArrayList(RetiredFaceBuffer) = .empty,
    retired_face_buffers_mutex: std.Io.Mutex = .init,

    /// Serializes the resource acquisition phase of an upload. Every holder of a
    /// pool, staging slice, or region outside this section is a fully provisioned
    /// upload on a bounded path to submission, so the flush-and-wait loops inside
    /// always wait on GPU progress and never on another blocked acquirer.
    admission_mutex: std.Io.Mutex = .init,

    flush_ctx: *anyopaque = undefined,
    flush_fn: ?*const fn (*anyopaque, std.Io) anyerror!void = null,
    /// Monotonic ns of the last transfer-stall log, to throttle repeated warnings.
    last_transfer_stall_log: std.atomic.Value(u64) = .init(0),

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

        try self.pool_reservoir.init(self.dev, vk_ctx.transfer_queue_family_index, &vk_ctx.vkalloc);
        return self;
    }

    pub fn deinit(self: *MeshUploader) void {
        for (self.retired_face_buffers.items) |entry| self.memory.gpuOnly().free(entry.slice);
        self.retired_face_buffers.deinit(self.allocator);

        self.pool_reservoir.deinit(self.dev, &self.vk_ctx.vkalloc);
        self.staging_ring.deinit(self.memory.cpuToGpu());
        self.region_allocator.deinit(self.memory.gpuOnly());
    }

    /// The renderer registers a callback that flushes its submission batch and retires
    /// completed uploads; the uploader calls it when it must make progress to free
    /// staging space, pools, or face buffer regions.
    pub fn setFlush(self: *MeshUploader, ctx: *anyopaque, flush_fn: *const fn (*anyopaque, std.Io) anyerror!void) void {
        self.flush_ctx = ctx;
        self.flush_fn = flush_fn;
    }

    fn flush(self: *MeshUploader, io: std.Io) !void {
        if (self.flush_fn) |flush_callback| try flush_callback(self.flush_ctx, io);
    }

    /// Everything an upload needs, acquired all-or-nothing by reserveUpload. Slot 0
    /// is the opaque mesh, slot 1 the transparent mesh; a zero-size slot holds null.
    pub const UploadReservation = struct {
        borrowed: CommandPoolReservoir.Borrowed,
        staging: [2]?[]u8,
        regions: [2]?GpuRegionAllocator.AllocResult,
        sizes: [2]vk.DeviceSize,
    };

    pub fn reserveUpload(self: *MeshUploader, io: std.Io, sizes: [2]vk.DeviceSize) !UploadReservation {
        self.admission_mutex.lockUncancelable(io);
        defer self.admission_mutex.unlock(io);

        const borrowed = try self.borrowPool(io);
        errdefer self.returnPool(borrowed.pool);

        const staging = try self.allocStagingPair(io, sizes);
        errdefer self.cancelStagingSlices(io, staging);

        var regions: [2]?GpuRegionAllocator.AllocResult = .{ null, null };
        errdefer self.freeReservedRegions(io, regions, sizes);
        for (sizes, &regions) |size, *slot| {
            if (size > 0) slot.* = try self.allocRegion(io, size);
        }

        return .{ .borrowed = borrowed, .staging = staging, .regions = regions, .sizes = sizes };
    }

    /// Releases a reservation whose upload never reached submission.
    pub fn cancelReservation(self: *MeshUploader, io: std.Io, reservation: UploadReservation) void {
        self.cancelStagingSlices(io, reservation.staging);
        self.freeReservedRegions(io, reservation.regions, reservation.sizes);
        self.returnPool(reservation.borrowed.pool);
    }

    /// Cancels in reverse order so the tail entry retracts the ring head first,
    /// letting the earlier entry become the tail and retract it further.
    fn cancelStagingSlices(self: *MeshUploader, io: std.Io, staging: [2]?[]u8) void {
        var reverse_index: usize = staging.len;
        while (reverse_index > 0) {
            reverse_index -= 1;
            if (staging[reverse_index]) |slice| self.staging_ring.cancel(io, slice);
        }
    }

    fn freeReservedRegions(self: *MeshUploader, io: std.Io, regions: [2]?GpuRegionAllocator.AllocResult, sizes: [2]vk.DeviceSize) void {
        const graphics_val = self.vk_ctx.frame_number.load(.acquire);
        for (regions, sizes) |region, size| {
            if (region) |res| self.region_allocator.freeRegion(io, res.offset, size, graphics_val);
        }
    }

    fn borrowPool(self: *MeshUploader, io: std.Io) !CommandPoolReservoir.Borrowed {
        while (true) {
            if (self.pool_reservoir.tryBorrowPool()) |borrowed_pool| return borrowed_pool;
            try self.flush(io);
            // Every pool is held by an upload whose transfer batch is still on the
            // GPU, so blocking on the transfer timeline is bounded and frees pools
            // as the uploads holding them retire.
            try self.waitForTransferCompletion(io);
        }
    }

    pub fn returnPool(self: *MeshUploader, pool: vk.CommandPool) void {
        self.pool_reservoir.returnPool(self.dev, pool);
    }

    /// Blocks until the transfer queue completes at least one more batch than it has
    /// now, or returns immediately when nothing is in flight. This is a non-cancelable
    /// Vulkan wait; callers must check `io.checkCancel()` first, and the timeout-and-retry
    /// loop logs instead of hanging silently on a stalled GPU.
    fn waitForTransferCompletion(self: *MeshUploader, io: std.Io) !void {
        try io.checkCancel();
        const last_submitted = self.vk_ctx.transfer_semaphore_value.load(.monotonic);
        const completed = try self.dev.getSemaphoreCounterValue(self.vk_ctx.transfer_semaphore);
        if (completed >= last_submitted) return;
        const wait_value = completed + 1;
        const result = try waitTimelineValue(self.dev, self.vk_ctx.transfer_semaphore, wait_value, transfer_wait_timeout_ns);
        if (result != .success) self.logTransferStall(io, wait_value, completed, last_submitted);
    }

    /// Logs a stalled transfer wait at most once per second. The counter did not
    /// advance within the timeout, meaning a batch the GPU should complete is stuck.
    fn logTransferStall(self: *MeshUploader, io: std.Io, wait_value: u64, completed: u64, last_submitted: u64) void {
        const now_ns: u64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        const last_log = self.last_transfer_stall_log.load(.monotonic);
        if (now_ns -| last_log < std.time.ns_per_s) return;
        self.last_transfer_stall_log.store(now_ns, .monotonic);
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
            // A full ring owns staging that only the GPU can release; wait for the
            // next transfer completion instead of busy-spinning.
            try self.waitForTransferCompletion(io);
        }
    }

    pub fn cancelStaging(self: *MeshUploader, io: std.Io, slice: []u8) void {
        self.staging_ring.cancel(io, slice);
    }

    pub fn bindStaging(self: *MeshUploader, io: std.Io, slice: []u8, timeline_value: u64) void {
        self.staging_ring.bind(io, slice, timeline_value);
    }

    /// True when transfer and graphics queues share a physical queue family; their
    /// submits then share the graphics queue mutex.
    fn sharedQueue(self: *const MeshUploader) bool {
        return self.vk_ctx.transfer_queue_family_index == self.vk_ctx.queue_family_index;
    }

    /// The mutex guarding transfer-queue submits. On a distinct transfer family it is
    /// the dedicated transfer mutex so submits do not queue behind graphics/present;
    /// on a shared family the queue mutex must serialize both queues' vkQueueSubmit.
    fn transferLock(self: *MeshUploader) *std.Io.Mutex {
        return if (self.sharedQueue()) &self.vk_ctx.queue_mutex else &self.vk_ctx.transfer_queue_mutex;
    }

    fn allocRegion(self: *MeshUploader, io: std.Io, buffer_size: vk.DeviceSize) !GpuRegionAllocator.AllocResult {
        while (true) {
            if (self.region_allocator.allocRegion(io, buffer_size)) |result| return result;

            try self.flush(io);

            // Allocating device memory can take hundreds of milliseconds, so it happens
            // before the queue locks the frame thread needs. Runs after the locks release.
            const new_slice = try self.memory.gpuOnly().alignedAlloc(u8, buf_align, try self.region_allocator.nextCapacity(io));
            var unused_slice: ?@TypeOf(new_slice) = new_slice;
            defer if (unused_slice) |slice| self.memory.gpuOnly().free(slice);

            // Drain the GPU before swapping the buffer, without holding the queue mutex
            // (the render thread needs it to advance the graphics timeline). Concurrent
            // growers may both drain; the retry after locking makes the double-drain benign.
            try self.vk_ctx.waitSubmittedFrames();

            const transfer_done_val = self.vk_ctx.transfer_semaphore_value.load(.acquire);
            if (transfer_done_val > 0) _ = try waitTimelineValue(self.dev, self.vk_ctx.transfer_semaphore, transfer_done_val, std.math.maxInt(u64));

            // Exclude concurrent transfer submits across the buffer swap and copy: a
            // submit referencing the old buffer must not race the graphics-side copy.
            // Lock order is always transfer then graphics, so no path can deadlock.
            const exclusive_transfer = !self.sharedQueue();
            if (exclusive_transfer) self.vk_ctx.transfer_queue_mutex.lockUncancelable(io);
            defer if (exclusive_transfer) self.vk_ctx.transfer_queue_mutex.unlock(io);

            self.vk_ctx.queue_mutex.lockUncancelable(io);
            defer self.vk_ctx.queue_mutex.unlock(io);

            // Another thread may have grown the buffer while we drained; retry first.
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
                // The copy above completed, but a frame recorded before the swap may still bind the
                // old buffer; freeing it now would be a use-after-free, so leak it instead.
                std.log.err("MeshUploader.allocRegion: failed to queue old face buffer for retirement ({any}); leaking it", .{err});
            };

            std.log.info("face data buffer grown", .{});
        }
    }

    pub fn freeMesh(self: *MeshUploader, io: std.Io, mesh: MeshBuffer, current_graphics_val: u64) void {
        self.region_allocator.freeRegion(io, mesh.byte_offset, mesh.byte_count, current_graphics_val);
    }

    /// Submits command buffers on the transfer queue, gated by the graphics timeline
    /// only as far as the batch's reused face regions require, and signals the
    /// transfer timeline. Returns the new transfer value.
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

        // Commit the counter only after the submit succeeds: a failed submit must
        // not claim a value the GPU never signals, or every later wait on it
        // (frames, drains, worker back-pressure) would block forever.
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
        // A dedicated lock, not the queue mutex: freeing a retired buffer is slow
        // and must not stall frame submission.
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

    /// The frame thread snapshots this once per frame so every barrier and bind of the
    /// frame agrees on the face buffer, even if a concurrent grow swaps it mid-frame.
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

    /// Acquire side of the cross-queue memory dependency: makes the upload batch's
    /// transfer writes to the face buffer visible to this frame's shaders.
    pub fn cmdAcquireFaceBuffer(self: *MeshUploader, cmd_buffer: vk.CommandBuffer, binding: GpuRegionAllocator.Binding) void {
        self.faceBufferBarrier(cmd_buffer, binding, .{ .all_transfer = true }, .{ .transfer_write = true }, face_stages, .{ .shader_read = true, .shader_write = true });
    }

    /// Release side: makes this frame's shader reads and visibility writes available
    /// before a later upload or a growth copy touches the buffer.
    pub fn cmdReleaseFaceBuffer(self: *MeshUploader, cmd_buffer: vk.CommandBuffer, binding: GpuRegionAllocator.Binding) void {
        self.faceBufferBarrier(cmd_buffer, binding, face_stages, .{ .shader_read = true, .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true, .transfer_write = true });
    }
};

/// Meshlets per task batch: one task workgroup tests a batch with one lane each.
pub const batch_meshlets: u32 = 32;

/// One chunk mesh as the culling shaders see it. Mirrors `Instance` in meshlet.glsl.
pub const Instance = extern struct {
    /// xyz: absolute chunk origin in blocks, w: block scale.
    origin_scale: [4]f32 align(16),
    /// First word of the mesh in the face buffer.
    data_word: u32,
    /// Zero marks an inactive slot.
    meshlet_count: u32,
    flags: Flags,
    /// Exclusive meshlet end per direction, two u16 per word.
    direction_ends: [3]u32,
    _pad: [2]u32 = @splat(0),

    pub const Flags = packed struct(u32) {
        transparent: bool,
        _: u31 = 0,
    };

    pub const inactive: Instance = .{ .origin_scale = @splat(0), .data_word = 0, .meshlet_count = 0, .flags = .{ .transparent = false }, .direction_ends = @splat(0) };

    pub fn packDirectionEnds(ends: [meshlet.direction_count]u16) [3]u32 {
        var packed_ends: [3]u32 = undefined;
        for (&packed_ends, 0..) |*word, i| word.* = @as(u32, ends[2 * i]) | @as(u32, ends[2 * i + 1]) << 16;
        return packed_ends;
    }
};

/// One culling and drawing viewpoint: the main camera or a shadow tile. Mirrors
/// `View` in meshlet.glsl.
pub const View = extern struct {
    /// Maps camera-relative positions to clip space, GLSL column-major.
    projview: [16]f32 align(16),
    /// Camera-relative frustum planes; inside when dot(xyz, p) + w >= 0.
    planes: [6][4]f32,
    /// xyz: absolute camera position, w: smallest chunk size that casts (shadow views).
    eye: [4]f32,
    pyramid_size: [2]f32,
    mip_count: u32,
    flags: Flags,
    /// Face directions that can face the view at all.
    direction_mask: u32,
    /// Bit of the meshlet visibility word this view records into.
    visibility_bit: u32,
    early_list: u32,
    late_list: u32,
    transparent_list: u32,
    _pad: [3]u32 = @splat(0),

    pub const Flags = packed struct(u32) {
        occlusion: bool,
        shadow: bool,
        _: u30 = 0,
    };

    pub const all_directions: u32 = (1 << meshlet.direction_count) - 1;
};

/// One batch list: the leading three words are the indirect mesh-task dispatch the
/// finalize pass writes. Mirrors `ListState` in meshlet.glsl.
pub const ListState = extern struct {
    group_x: u32 = 0,
    group_y: u32 = 0,
    group_z: u32 = 0,
    count: u32 = 0,
    base: u32,
    capacity: u32,
    _pad: [2]u32 = @splat(0),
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

/// The per-frame root every shader reaches through the push constants, followed by
/// `max_views` views. Mirrors `GlobalsBuffer` in meshlet.glsl.
pub const Globals = extern struct {
    instances: u64,
    instance_visibility: u64,
    faces: u64,
    batches: u64,
    lists: u64,
    stats: u64,
    instance_count: u32,
    _pad: [3]u32 = @splat(0),
};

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
    const sizes = .{ .{ Instance, 48 }, .{ View, 224 }, .{ ListState, 32 }, .{ Stats, 56 }, .{ Globals, 64 }, .{ PushConstants, 32 } };
    for (sizes) |entry| {
        if (@sizeOf(entry[0]) != entry[1]) @compileError(@typeName(entry[0]) ++ " size mismatch with meshlet.glsl");
    }
    if (@offsetOf(View, "pyramid_size") != 176 or @offsetOf(View, "early_list") != 200) @compileError("View layout mismatch with meshlet.glsl");
}

/// Shadow tiles one frame can render; each gets its own view and pair of lists.
pub const max_shadow_tiles = 32;
pub const max_views = 1 + max_shadow_tiles;
pub const main_view: u32 = 0;

/// Batch regions: the main view's three lists, then one early and one late region the
/// shadow tiles reuse one after another.
const BatchRegion = enum(u32) { main_early, main_late, main_transparent, shadow_early, shadow_late };
const batch_region_count = std.enums.values(BatchRegion).len;
pub const list_count = 3 + 2 * max_shadow_tiles;

/// Lists of the main view: early, late, transparent.
pub fn mainLists() [3]u32 {
    return .{ 0, 1, 2 };
}

/// Early and late list indices of shadow tile `tile`.
pub fn shadowLists(tile: u32) [2]u32 {
    return .{ 3 + 2 * tile, 4 + 2 * tile };
}

pub const cull_buffer_alignment: std.mem.Alignment = .fromByteUnits(256);

/// The head of a frame's device allocation; the batch regions follow it. Each frame
/// starts from `MeshletScene.initialCounters`.
pub const FrameCounters = extern struct {
    lists: [list_count]ListState,
    stats: Stats = .{},
};

comptime {
    if (@offsetOf(FrameCounters, "stats") % 16 != 0 or @sizeOf(FrameCounters) % 8 != 0) @compileError("FrameCounters breaks the buffer_reference alignment in meshlet.glsl");
}

const FrameResources = struct {
    globals: []align(cull_buffer_alignment.toByteUnits()) u8 = &.{},
    globals_address: u64 = 0,
    /// `FrameCounters`, then the batch regions. One allocation, because the backing
    /// allocator maps only allocations above its bucket size to their own buffer.
    device: []align(cull_buffer_alignment.toByteUnits()) u8 = &.{},
    device_buffer: vk.Buffer = .null_handle,
    device_address: u64 = 0,
    readback: []align(cull_buffer_alignment.toByteUnits()) Stats = &.{},
    readback_buffer: vk.Buffer = .null_handle,
    readback_offset: vk.DeviceSize = 0,

    fn free(self: FrameResources, memory: *GpuMemory) void {
        if (self.globals.len > 0) memory.cpuToGpu().free(self.globals);
        if (self.device.len > 0) memory.gpuOnly().free(self.device);
        if (self.readback.len > 0) memory.cpuToGpu().free(self.readback);
    }
};

/// GPU-driven meshlet scene: one persistent instance slot per chunk mesh, plus the
/// per-frame globals, batch lists, and counters the culling shaders fill. Only the
/// frame thread touches it, between beginFrame and the first recorded cull, so its
/// bookkeeping is plain values.
pub const MeshletScene = struct {
    vk_ctx: *VulkanContext,
    allocator: std.mem.Allocator,
    dev: DeviceProxy,
    memory: *GpuMemory,

    instances: []align(cull_buffer_alignment.toByteUnits()) Instance = &.{},
    instances_address: u64 = 0,
    /// Task batches each slot's mesh needs; their sum bounds every batch list.
    slot_batches: []u32 = &.{},
    total_batches: u32 = 0,
    index_pool: IndexPool = undefined,
    /// One past the highest slot that may hold a live instance.
    max_allocated_index: u32 = 0,

    /// One u32 per instance slot: nonzero when the instance passed the main view's last
    /// late cull. Wrong values only cost performance, never correctness.
    instance_visibility: []align(cull_buffer_alignment.toByteUnits()) u32 = &.{},
    instance_visibility_buffer: vk.Buffer = .null_handle,
    instance_visibility_address: u64 = 0,
    /// True when the visibility buffer holds garbage (fresh or regrown); the next
    /// recorded frame zero-fills it before the early cull reads it.
    instance_visibility_needs_clear: bool = true,

    frames: [VulkanContext.max_frames_in_flight]FrameResources = @splat(.{}),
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

        self.index_pool = try IndexPool.init(allocator, initial_instances);
        self.slot_batches = try allocator.alloc(u32, initial_instances);
        @memset(self.slot_batches, 0);
        try self.allocInstanceBuffers(initial_instances);
        for (&self.frames) |*frame| frame.* = try self.allocFrame(self.batch_capacity);
    }

    pub fn deinit(self: *MeshletScene) void {
        for (self.frames) |frame| frame.free(self.memory);
        if (self.instances.len > 0) self.memory.cpuToGpu().free(self.instances);
        if (self.instance_visibility.len > 0) self.memory.gpuOnly().free(self.instance_visibility);
        if (self.slot_batches.len > 0) {
            self.allocator.free(self.slot_batches);
            self.index_pool.deinit(self.allocator);
        }
    }

    fn allocInstanceBuffers(self: *MeshletScene, capacity: usize) !void {
        const instances = try self.memory.cpuToGpu().alignedAlloc(Instance, cull_buffer_alignment, capacity);
        errdefer self.memory.cpuToGpu().free(instances);
        const visibility = try self.memory.gpuOnly().alignedAlloc(u32, cull_buffer_alignment, capacity);
        @memset(instances, .inactive);
        @memcpy(instances[0..self.instances.len], self.instances);
        if (self.instances.len > 0) self.memory.cpuToGpu().free(self.instances);
        if (self.instance_visibility.len > 0) self.memory.gpuOnly().free(self.instance_visibility);

        self.instances = instances;
        self.instances_address = self.memory.deviceAddress(self.dev, .cpu_to_gpu, instances.ptr);
        self.instance_visibility = visibility;
        self.instance_visibility_buffer = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, visibility.ptr).buffer;
        self.instance_visibility_address = self.memory.deviceAddress(self.dev, .gpu_only, visibility.ptr);
        self.instance_visibility_needs_clear = true;
    }

    fn allocFrame(self: *MeshletScene, batch_capacity: u32) !FrameResources {
        var frame: FrameResources = .{};
        errdefer frame.free(self.memory);
        frame.globals = try self.memory.cpuToGpu().alignedAlloc(u8, cull_buffer_alignment, @sizeOf(Globals) + max_views * @sizeOf(View));
        frame.globals_address = self.memory.deviceAddress(self.dev, .cpu_to_gpu, frame.globals.ptr);
        frame.device = try self.memory.gpuOnly().alignedAlloc(u8, cull_buffer_alignment, @sizeOf(FrameCounters) + @as(usize, batch_capacity) * batch_region_count * @sizeOf([2]u32));
        frame.device_buffer = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, frame.device.ptr).buffer;
        frame.device_address = self.memory.deviceAddress(self.dev, .gpu_only, frame.device.ptr);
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
            if (self.index_pool.allocIndex()) |idx| break idx;
            try self.growInstances();
        };
        self.max_allocated_index = @max(self.max_allocated_index, index + 1);
        return index;
    }

    /// Publishes `mesh` in its slot at the given chunk origin and block scale.
    pub fn writeInstance(self: *MeshletScene, mesh: MeshBuffer, transparent: bool, origin: @Vector(3, f32), scale: f32) void {
        std.debug.assert(mesh.byte_offset % @sizeOf(u32) == 0);
        self.instances[mesh.gpu_index] = .{
            .origin_scale = .{ origin[0], origin[1], origin[2], scale },
            .data_word = @intCast(mesh.byte_offset / @sizeOf(u32)),
            .meshlet_count = mesh.meshlet_count,
            .flags = .{ .transparent = transparent },
            .direction_ends = Instance.packDirectionEnds(mesh.direction_ends),
        };
        self.setSlotBatches(mesh.gpu_index, mesh.batchCount());
    }

    /// Deactivates a slot without freeing its index (retirement happens later).
    pub fn markInactive(self: *MeshletScene, gpu_index: u32) void {
        self.instances[gpu_index].meshlet_count = 0;
        self.setSlotBatches(gpu_index, 0);
    }

    pub fn releaseInstance(self: *MeshletScene, gpu_index: u32) void {
        self.markInactive(gpu_index);
        self.index_pool.freeIndex(gpu_index);
        self.tryShrinkMaxAllocatedIndex(gpu_index);
    }

    fn setSlotBatches(self: *MeshletScene, gpu_index: u32, batches: u32) void {
        self.total_batches = self.total_batches - self.slot_batches[gpu_index] + batches;
        self.slot_batches[gpu_index] = batches;
    }

    /// Grows every frame's batch regions so a list can hold every live batch. Runs on
    /// the frame thread before recording.
    pub fn ensureBatchCapacity(self: *MeshletScene) !void {
        if (self.total_batches <= self.batch_capacity) return;
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "growBatchCapacity" });
        defer zone.end();
        var new_capacity = self.batch_capacity;
        while (new_capacity < self.total_batches) new_capacity = try std.math.mul(u32, new_capacity, 2);
        std.log.info("MeshletScene: growing batch capacity from {d} to {d}", .{ self.batch_capacity, new_capacity });

        // Only submitted frames read the per-frame buffers.
        try self.vk_ctx.waitSubmittedFrames();
        var new_frames: [VulkanContext.max_frames_in_flight]FrameResources = @splat(.{});
        var allocated: usize = 0;
        errdefer for (new_frames[0..allocated]) |new_frame| new_frame.free(self.memory);
        for (&new_frames) |*new_frame| {
            new_frame.* = try self.allocFrame(new_capacity);
            allocated += 1;
        }
        for (&self.frames, new_frames) |*old, new_frame| {
            old.free(self.memory);
            old.* = new_frame;
        }
        self.batch_capacity = new_capacity;
    }

    fn growInstances(self: *MeshletScene) !void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "growInstances" });
        defer zone.end();
        const new_capacity = self.instances.len * 2;
        std.log.info("MeshletScene: growing instances from {d} to {d}", .{ self.instances.len, new_capacity });

        // Only graphics frames read the instance and visibility buffers, and growth runs on
        // the frame thread before it records, so the old buffers are unused once this returns.
        try self.vk_ctx.waitSubmittedFrames();

        // Every step leaves a consistent scene on failure: the pool hands out new slots
        // only after both slot arrays cover them.
        const old_capacity = self.instances.len;
        try self.allocInstanceBuffers(new_capacity);
        self.slot_batches = try self.allocator.realloc(self.slot_batches, new_capacity);
        @memset(self.slot_batches[old_capacity..], 0);
        try self.index_pool.grow(self.allocator, @intCast(new_capacity));
    }

    fn tryShrinkMaxAllocatedIndex(self: *MeshletScene, freed_gpu_index: u32) void {
        if (freed_gpu_index + 1 < self.max_allocated_index) return;

        var new_max: u32 = freed_gpu_index;
        while (new_max > 0) : (new_max -= 1) {
            if (self.instances[new_max - 1].meshlet_count != 0) break;
        }

        self.max_allocated_index = new_max;
    }

    /// Writes this frame's globals; `faces_address` is the face buffer's device address.
    pub fn writeGlobals(self: *MeshletScene, frame_idx: u32, faces_address: u64) void {
        const frame_resources = &self.frames[frame_idx];
        const globals: Globals = .{
            .instances = self.instances_address,
            .instance_visibility = self.instance_visibility_address,
            .faces = faces_address,
            .batches = frame_resources.device_address + @sizeOf(FrameCounters),
            .lists = frame_resources.device_address + @offsetOf(FrameCounters, "lists"),
            .stats = frame_resources.device_address + @offsetOf(FrameCounters, "stats"),
            .instance_count = self.max_allocated_index,
        };
        @memcpy(frame_resources.globals[0..@sizeOf(Globals)], std.mem.asBytes(&globals));
    }

    pub fn writeView(self: *MeshletScene, frame_idx: u32, view_index: u32, view: View) void {
        std.debug.assert(view_index < max_views);
        const offset = @sizeOf(Globals) + @as(usize, view_index) * @sizeOf(View);
        @memcpy(self.frames[frame_idx].globals[offset..][0..@sizeOf(View)], std.mem.asBytes(&view));
    }

    /// Zero counters and every list empty, each pointing at its batch region.
    pub fn initialCounters(self: *const MeshletScene) FrameCounters {
        var counters: FrameCounters = .{ .lists = undefined };
        for (&counters.lists, 0..) |*list, index| {
            const region: BatchRegion = if (index < 3)
                @fromBackingInt(@intCast(index))
            else if ((index - 3) % 2 == 0) .shadow_early else .shadow_late;
            list.* = .{ .base = @backingInt(region) * self.batch_capacity, .capacity = self.batch_capacity };
        }
        return counters;
    }

    /// The counters this frame slot copied back the last time it was submitted.
    pub fn readStats(self: *const MeshletScene, frame_idx: u32) Stats {
        return self.frames[frame_idx].readback[0];
    }
};

/// A 1 MiB region allocator over a fake buffer handle, backed by `gpa`.
fn testRegionAllocator(gpa: std.mem.Allocator) !GpuRegionAllocator {
    return .init(gpa, try gpa.alignedAlloc(u8, buf_align, 1024 * 1024), @fromBackingInt(@intCast(1)), 0);
}

test "GpuRegionAllocator safe_graphics propagation" {
    const io = std.testing.io;
    var allocator = try testRegionAllocator(std.testing.allocator);
    defer allocator.deinit(std.testing.allocator);

    const fresh = allocator.allocRegion(io, 64).?;
    try std.testing.expectEqual(@as(u64, 0), fresh.safe_graphics);

    allocator.freeRegion(io, fresh.offset, 64, 42);
    const reused = allocator.allocRegion(io, 64).?;
    try std.testing.expectEqual(@as(u64, 42), reused.safe_graphics);

    // Adjacent frees merge, and the merged region keeps the max safety value.
    allocator.freeRegion(io, fresh.offset, 32, 7);
    allocator.freeRegion(io, fresh.offset + 32, 32, 13);
    const merged = allocator.allocRegion(io, 64).?;
    try std.testing.expectEqual(@as(u64, 13), merged.safe_graphics);
}
test "GpuRegionAllocator out-of-order frees merge" {
    const io = std.testing.io;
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

test "MeshBuffer batchCount rounds each direction up" {
    const mesh: MeshBuffer = .{ .byte_offset = 0, .byte_count = 0, .meshlet_count = 70, .direction_ends = .{ 1, 1, 33, 65, 66, 70 }, .gpu_index = 0 };
    try std.testing.expectEqual(@as(u32, 1 + 0 + 1 + 1 + 1 + 1), mesh.batchCount());
}

test "initialCounters point every list at its region" {
    var scene: MeshletScene = undefined;
    scene.batch_capacity = 100;
    const lists = scene.initialCounters().lists;
    for (mainLists(), [3]u32{ 0, 100, 200 }) |list, base| try std.testing.expectEqual(base, lists[list].base);
    const tile_lists = shadowLists(max_shadow_tiles - 1);
    try std.testing.expectEqual(@as(u32, 300), lists[tile_lists[0]].base);
    try std.testing.expectEqual(@as(u32, 400), lists[tile_lists[1]].base);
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

    // Zero sizes yield null slots without consuming space.
    const empty = (try ring.allocPair(io, .{ 0, 0 })).?;
    try std.testing.expectEqual(null, empty[0]);
    try std.testing.expectEqual(null, empty[1]);

    const pair = (try ring.allocPair(io, .{ 8, 16 })).?;
    try std.testing.expectEqual(8, pair[0].?.len);
    try std.testing.expectEqual(16, pair[1].?.len);

    // A pair that does not fit as a whole is refused entirely; nothing is consumed.
    try std.testing.expectEqual(null, try ring.allocPair(io, .{ 512, 512 }));

    // After both slices retire, the refused pair fits again.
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

    const Off = struct {
        fn run(r: *const StagingRing, slice: []const u8) vk.DeviceSize {
            return @intCast(@intFromPtr(slice.ptr) - @intFromPtr(r.mapping.ptr));
        }
    }.run;

    const a = (try ring.alloc(io, 256)).?;
    const b = (try ring.alloc(io, 256)).?;
    const c = (try ring.alloc(io, 256)).?;
    const d = (try ring.alloc(io, 256)).?;
    try std.testing.expectEqual(@as(vk.DeviceSize, 0), Off(&ring, a));
    try std.testing.expectEqual(@as(vk.DeviceSize, 256), Off(&ring, b));
    try std.testing.expectEqual(@as(vk.DeviceSize, 512), Off(&ring, c));
    try std.testing.expectEqual(@as(vk.DeviceSize, 768), Off(&ring, d));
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
    try std.testing.expectEqual(@as(vk.DeviceSize, 0), Off(&ring, e));
    @memset(e, 0xee);

    // Split gap is exactly [256, 512): 257 aligns to 512 and is refused ...
    try std.testing.expect((try ring.alloc(io, 257)) == null);

    // ... while 256 fits exactly and fills the ring to head == tail with live entries.
    const f = (try ring.alloc(io, 256)).?;
    try std.testing.expectEqual(@as(vk.DeviceSize, 256), Off(&ring, f));
    @memset(f, 0xff);

    // Degenerate full: head == tail with live entries, so even 1 byte is refused.
    // With head < tail misclassification this wraps to 512 and overwrites c.
    try std.testing.expect((try ring.alloc(io, 1)) == null);
    try std.testing.expect((try ring.allocPair(io, .{ 8, 8 })) == null);

    // The wrap and gap fill only reused retired bytes; live slices are intact.
    try std.testing.expect(c[0] == 0xcc and d[0] == 0xdd and e[0] == 0xee and f[0] == 0xff);
}
