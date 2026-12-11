const std = @import("std");
const vk = @import("vulkan");
const zignal = @import("zignal");

const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const utils = @import("../../../libs/utils.zig");

/// The moon's texture in the pack root. Its disc fills the square image, and transparent texels are sky.
const file_name = "moon.png";

/// The moon's RGBA8 texels in device memory, rows top first, uploaded once by `init`.
texels: []align(gpu.cull_buffer_alignment.toByteUnits()) u8,

const MoonTexture = @This();

/// What `init` needs to read the pack's moon image and upload it.
pub const Assets = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    single_time: *core.SingleTime,
    selected_pack: []const u8,
};

/// Loads `packs/<pack>/moon.png`. The default pack writes its built-in moon when the file is missing. Another pack
/// without one falls back to the built-in moon.
pub fn init(dev: vk.DeviceProxy, memory: *gpu.GpuMemory, assets: Assets) !MoonTexture {
    const io = assets.io;
    const allocator = assets.allocator;
    const built_in = @import("sky_assets").moon;
    const pack = try utils.openPackDir(io, allocator, assets.selected_pack, "");
    defer allocator.free(pack.path);
    defer pack.dir.close(io);

    const bytes = pack.dir.readFileAlloc(io, file_name, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => fallback: {
            if (pack.is_default) {
                try pack.dir.writeFile(io, .{ .data = built_in, .sub_path = file_name });
            } else {
                std.log.warn("sky: {s}{s} not found, using the built-in moon", .{ pack.path, file_name });
            }
            break :fallback try allocator.dupe(u8, built_in);
        },
        else => |e| return e,
    };
    defer allocator.free(bytes);

    var image = zignal.Image(zignal.Rgba(u8)).loadFromBytes(io, allocator, bytes) catch |err| {
        std.log.err("sky: {s}{s} is not a readable image: {any}", .{ pack.path, file_name, err });
        return err;
    };
    defer image.deinit(allocator);
    if (image.rows != image.cols or image.rows == 0) {
        std.log.err("sky: {s}{s} must be square, got {d}x{d}", .{ pack.path, file_name, image.cols, image.rows });
        return error.MoonTextureNotSquare;
    }
    const texel_bytes = image.asBytes();

    const staging = try memory.cpuToGpu().alloc(u8, texel_bytes.len);
    defer memory.cpuToGpu().free(staging);
    @memcpy(staging, texel_bytes);
    const texels = try memory.gpuOnly().alignedAlloc(u8, gpu.cull_buffer_alignment, texel_bytes.len);
    errdefer memory.gpuOnly().free(texels);

    const cmd = try assets.single_time.begin();
    const src = memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, staging.ptr);
    const dst = memory.backing_allocator.getBufferAndOffset(.gpu_only, texels.ptr);
    const copy: vk.BufferCopy = .{ .src_offset = src.offset, .dst_offset = dst.offset, .size = texel_bytes.len };
    dev.cmdCopyBuffer(cmd, src.buffer, dst.buffer, (&copy)[0..1]);
    // `end` waits for the copy, so the staging slice is free to release after it.
    try assets.single_time.end(io, cmd);
    return .{ .texels = texels };
}

pub fn deinit(self: MoonTexture, memory: *gpu.GpuMemory) void {
    memory.gpuOnly().free(self.texels);
}

/// The device address of the first texel.
pub fn address(self: MoonTexture, dev: vk.DeviceProxy, memory: *gpu.GpuMemory) u64 {
    return memory.deviceAddress(dev, .gpu_only, self.texels.ptr);
}

/// Texels along each side of the square image.
pub fn size(self: MoonTexture) u32 {
    return std.math.sqrt(@as(u32, @intCast(self.texels.len / 4)));
}

test {
    std.testing.refAllDecls(@This());
}
