const std = @import("std");
const tracy = @import("tracy");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");

const sky_vert_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("sky_vert_spv")));
const sky_frag_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("sky_frag_spv")));

pub const max_planets: usize = 4;

const min_day_length_sec: f32 = 0.001;

/// Tunable sky values stored in RenderOptions. Plain arrays (no vectors) so the config can
/// be serialized to zon and edited through the struct_ui without layout concerns.
pub const SkyConfig = struct {
    sun_color: [4]f32,
    sun_glow_color: [4]f32,
    sun_angular_radius: f32,
    sun_glow_power: f32,
    sun_intensity: f32,
    moon_color: [4]f32,
    moon_angular_radius: f32,
    moon_phase: f32,
    planet_dirs: [max_planets][4]f32,
    planet_colors: [max_planets][4]f32,
    planet_radii: [max_planets]f32,
    planet_count: f32,
    star_density: f32,
    star_seed: f32,
    star_brightness_min: f32,
    star_brightness_max: f32,
    zenith_color: [4]f32,
    horizon_color: [4]f32,
    ground_color: [4]f32,
    sun_scatter: [4]f32,
    transition_power: f32,
    exposure: f32,

    pub fn default() SkyConfig {
        return .{
            .sun_color = .{ 1.0, 0.95, 0.85, 0.0 },
            .sun_glow_color = .{ 1.0, 0.6, 0.3, 0.0 },
            .sun_angular_radius = std.math.degreesToRadians(2.0),
            .sun_glow_power = 400.0,
            .sun_intensity = 1.2,
            .moon_color = .{ 0.9, 0.9, 0.95, 0.0 },
            .moon_angular_radius = std.math.degreesToRadians(1.4),
            .moon_phase = 1.0,
            .planet_dirs = .{
                .{ 0.7, 0.2, 0.4, 0.0 },
                .{ -0.6, 0.35, -0.2, 0.0 },
                .{ 0.1, -0.4, 0.8, 0.0 },
                .{ 0.5, 0.0, -0.7, 0.0 },
            },
            .planet_colors = .{
                .{ 0.8, 0.6, 0.4, 0.0 },
                .{ 0.5, 0.7, 0.9, 0.0 },
                .{ 0.9, 0.5, 0.5, 0.0 },
                .{ 0.6, 0.8, 0.6, 0.0 },
            },
            .planet_radii = .{ std.math.degreesToRadians(0.6), std.math.degreesToRadians(0.4), std.math.degreesToRadians(0.5), std.math.degreesToRadians(0.3) },
            .planet_count = 0,
            .star_density = 55.0,
            .star_seed = 1.0,
            .star_brightness_min = 0.02,
            .star_brightness_max = 0.9,
            // The sky writes these colors directly to the UNORM swapchain, so they are
            // display-ready (not linear). Keep them saturated so the day sky reads blue.
            .zenith_color = .{ 0.1, 0.32, 0.85, 0.0 },
            .horizon_color = .{ 0.35, 0.58, 0.9, 0.0 },
            .ground_color = .{ 0.35, 0.32, 0.3, 0.0 },
            .sun_scatter = .{ 0.9, 0.5, 0.2, 0.0 },
            .transition_power = 1.0,
            .exposure = 1.0,
        };
    }
};

/// std430 storage-block layout mirrored by sky.frag. All vector members are vec4s so Zig
/// and GLSL agree on 16-byte slots. The shader uses `.xyz`. The direction members (`sun_dir`,
/// `moon_dir`, `planet_dirs`) hold unit vectors, normalized by `assembleParams`.
pub const SkyParams = extern struct {
    camera_front: [4]f32 align(16),
    camera_side: [4]f32 align(16),
    camera_up: [4]f32 align(16),
    tan_factor: f32,
    tan_half: f32,
    sun_dir: [4]f32 align(16),
    sun_color: [4]f32 align(16),
    sun_glow_color: [4]f32 align(16),
    sun_angular_radius: f32,
    sun_glow_power: f32,
    sun_intensity: f32,
    moon_dir: [4]f32 align(16),
    moon_color: [4]f32 align(16),
    moon_angular_radius: f32,
    moon_phase: f32,
    planet_dirs: [max_planets][4]f32 align(16),
    planet_colors: [max_planets][4]f32 align(16),
    planet_radii: [max_planets]f32,
    planet_count: f32,
    star_density: f32,
    star_seed: f32,
    star_brightness_min: f32,
    star_brightness_max: f32,
    zenith_color: [4]f32 align(16),
    horizon_color: [4]f32 align(16),
    ground_color: [4]f32 align(16),
    sun_scatter: [4]f32 align(16),
    transition_power: f32,
    exposure: f32,
    /// Frame-constant values `assembleParams` derives so the fragment shader does not
    /// recompute them per pixel. The formulas are the same f32 ones the shader used.
    sun_above_horizon: f32,
    moon_above_horizon: f32,
    day_factor: f32,
    moon_lit_bias: f32,
    moon_sun_side: [4]f32 align(16),

    /// GPU-side params from the user config. `SkyParams` mirrors every `SkyConfig` field, so
    /// this copies each field by name. `assembleParams` writes the per-frame fields
    /// (`camera_*`, `tan_*`, `sun_dir`, `moon_dir`) and the normalized `planet_dirs`, so this
    /// leaves those undefined instead of writing them twice.
    fn fromConfig(cfg: SkyConfig) SkyParams {
        var params: SkyParams = undefined;
        inline for (@typeInfo(SkyConfig).@"struct".field_names) |name| @field(params, name) = @field(cfg, name);
        return params;
    }
};

/// Sun direction from the epoch-based day cycle, fixed in world space. The sun orbits in
/// the YZ plane (elevation follows `day_length_sec`) and never depends on the camera.
/// The sign matches the original `zm.rotationRH`-derived direction: (0, cos, -sin).
fn computeSunDirection(io: std.Io, day_length_sec: f32) @Vector(3, f32) {
    const now_ns: f64 = @floatFromInt(std.Io.Timestamp.now(io, .real).nanoseconds);
    const day_seconds: f64 = @as(f64, @max(min_day_length_sec, day_length_sec));
    const day_turns = @rem(now_ns / (day_seconds * std.time.ns_per_s), 1.0);
    const radians: f32 = @floatCast(day_turns * std.math.tau);
    return .{ 0.0, @cos(radians), @sin(radians) };
}

/// Per-frame sky data: the GPU params plus the sun direction shared with chunk lighting.
pub const FrameSky = struct {
    params: SkyParams,
    sun_dir: @Vector(3, f32),
};

/// Builds the per-frame sky params from the user config: the sun/moon directions and the
/// camera basis. No matrix inversion — the projection's inverse reduces to two scalars
/// (`tan_factor`, `tan_half`) because the view is a pure rotation about the origin.
pub fn assembleParams(
    io: std.Io,
    cfg: SkyConfig,
    camera_front: @Vector(3, f32),
    aspect: f32,
    fov_radians: f32,
    day_length_sec: f32,
) FrameSky {
    const sun_dir = computeSunDirection(io, day_length_sec);
    var params = SkyParams.fromConfig(cfg);
    params.sun_dir = .{ sun_dir[0], sun_dir[1], sun_dir[2], 0.0 };
    params.moon_dir = .{ -sun_dir[0], -sun_dir[1], -sun_dir[2], 0.0 };
    // The shader relies on unit-length directions, so normalize the planets here instead of
    // once per pixel. `computeSunDirection` already returns unit sun/moon directions.
    for (&params.planet_dirs) |*dir| {
        const unit = normalize3(.{ dir[0], dir[1], dir[2] });
        dir.* = .{ unit[0], unit[1], unit[2], 0.0 };
    }

    // Frame constants the shader would otherwise rebuild for every pixel. The sun never
    // depends on the camera, so the horizon factors and the moon's lit fraction stay fixed
    // for the whole frame. The moon is exactly antipodal to the sun, so its lit fraction and
    // the sun direction across its disc (`sun_side`) are constants too.
    const sun_elev = sun_dir[1];
    params.sun_above_horizon = smoothstep(-0.01, 0.02, sun_elev);
    params.moon_above_horizon = smoothstep(-0.01, 0.02, -sun_elev);
    params.day_factor = smoothstep(-0.1, 0.25, sun_elev);

    const moon_dir: @Vector(3, f32) = -sun_dir;
    const phase = std.math.clamp(-dot3(moon_dir, sun_dir) * 0.5 + 0.5, 0.0, 1.0);
    const to_sun = sun_dir - moon_dir * @as(@Vector(3, f32), @splat(dot3(sun_dir, moon_dir)));
    const sun_side = to_sun / @as(@Vector(3, f32), @splat(@max(@sqrt(dot3(to_sun, to_sun)), 1e-6)));
    params.moon_sun_side = .{ sun_side[0], sun_side[1], sun_side[2], 0.0 };
    params.moon_lit_bias = 2.0 * phase - 1.0;

    const world_up: @Vector(3, f32) = .{ 0.0, 1.0, 0.0 };
    var side = cross3(camera_front, world_up);
    if (dot3(side, side) == 0.0) {
        // Front exactly parallel to world up: the scene's lookAtRH is degenerate here too,
        // so any perpendicular axis is as good as another.
        side = cross3(camera_front, .{ 0.0, 0.0, 1.0 });
    }
    side = normalize3(side);
    const up = cross3(side, camera_front);

    const tan_half = @tan(fov_radians / 2.0);
    params.camera_front = .{ camera_front[0], camera_front[1], camera_front[2], 0.0 };
    params.camera_side = .{ side[0], side[1], side[2], 0.0 };
    params.camera_up = .{ up[0], up[1], up[2], 0.0 };
    params.tan_factor = aspect * tan_half;
    params.tan_half = tan_half;
    return .{ .params = params, .sun_dir = sun_dir };
}

fn cross3(a: @Vector(3, f32), b: @Vector(3, f32)) @Vector(3, f32) {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn dot3(a: @Vector(3, f32), b: @Vector(3, f32)) f32 {
    return @reduce(.Add, a * b);
}

fn normalize3(v: @Vector(3, f32)) @Vector(3, f32) {
    return v / @as(@Vector(3, f32), @splat(@sqrt(dot3(v, v))));
}

/// GLSL `smoothstep`, so the host and sky.frag agree on the frame-constant horizon ramps.
fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

comptime {
    // Assert the Zig layout is exactly std430 (what sky.frag reads): vec4 members align to
    // 16 bytes, scalars to 4, and the struct rounds up to 16. A field's base alignment is its
    // declared alignment, or else the larger of the type's natural alignment and its size,
    // capped at 16. Zig aligns a bare `[4]f32` to 4, so the size term is what makes a dropped
    // `align(16)` on a vec4 member fail here instead of silently shifting every later uniform.
    const info = @typeInfo(SkyParams).@"struct";
    var offset: usize = 0;
    for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
        const alignment = @min(attr.@"align" orelse @max(@alignOf(F), @sizeOf(F)), 16);
        offset = std.mem.alignForward(usize, offset, alignment);
        if (@offsetOf(SkyParams, name) != offset) @compileError(std.fmt.comptimePrint("SkyParams.{s} offset mismatch (expected {d}, got {d})", .{ name, offset, @offsetOf(SkyParams, name) }));
        offset += @sizeOf(F);
    }
    if (@sizeOf(SkyParams) != std.mem.alignForward(usize, offset, 16)) @compileError("SkyParams size mismatch");
}

/// Everything the sky pass needs to record itself, gathered by the caller (VulkanRenderer).
pub const RecordContext = struct {
    cmd_buffer: vk.CommandBuffer,
    frame_idx: u32,
    extent: vk.Extent2D,
    color_image: vk.Image,
    color_view: vk.ImageView,
    depth_image: vk.Image,
    depth_view: vk.ImageView,
    depth_aspect_mask: vk.ImageAspectFlags,
    frame_sequence: u64,
    msaa_color_image: ?vk.Image = null,
    msaa_color_view: ?vk.ImageView = null,
    color_resolve_view: ?vk.ImageView = null,
    msaa_depth_image: ?vk.Image = null,
    msaa_depth_view: ?vk.ImageView = null,
    depth_resolve_view: ?vk.ImageView = null,
    depth_resolve_mode: vk.ResolveModeFlags = .{},
    msaa_sample_count: u32 = 1,
};

/// Renders a fully procedural sky (atmosphere gradient, sun, moon, planets, hash-based
/// stars) as a single fullscreen pass into the scene's color target, clearing depth to far
/// so opaque geometry draws in front. No geometry, no textures, no per-frame allocations.
pub const SkyRenderer = @This();

allocator: std.mem.Allocator,
vk_ctx: *VulkanContext,
dev: DeviceProxy,
memory: *gpu.GpuMemory,

pipeline: vk.Pipeline = .null_handle,
pipeline_layout: vk.PipelineLayout = .null_handle,
descriptor_set_layout: vk.DescriptorSetLayout = .null_handle,
descriptor_pool: vk.DescriptorPool = .null_handle,
descriptor_sets_per_frame: []vk.DescriptorSet = &.{},
/// Per-frame CPU mappings of the `SkyParams` storage buffers.
param_buffers: [VulkanContext.max_frames_in_flight][]align(16) u8 = @splat(&.{}),

pub fn init(allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *gpu.GpuMemory) !SkyRenderer {
    var self: SkyRenderer = .{
        .allocator = allocator,
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .memory = memory,
    };
    errdefer self.deinit();

    const binding = vk.DescriptorSetLayoutBinding{
        .binding = 0,
        .descriptor_type = .storage_buffer,
        .descriptor_count = 1,
        .stage_flags = .{ .fragment = true },
        .p_immutable_samplers = null,
    };
    self.descriptor_set_layout = try core.createDescriptorSetLayout(self.dev, &self.vk_ctx.vkalloc, .{}, (&binding)[0..1]);

    self.pipeline_layout = try self.dev.createPipelineLayout(&.{
        .flags = .{},
        .set_layout_count = 1,
        .p_set_layouts = (&self.descriptor_set_layout)[0..1],
        .push_constant_range_count = 0,
        .p_push_constant_ranges = null,
    }, &self.vk_ctx.vkalloc);

    const pool_size = vk.DescriptorPoolSize{ .type = .storage_buffer, .descriptor_count = @intCast(VulkanContext.max_frames_in_flight) };
    try core.createFrameDescriptorPool(
        self.dev,
        allocator,
        &self.vk_ctx.vkalloc,
        &self.descriptor_pool,
        self.descriptor_set_layout,
        &self.descriptor_sets_per_frame,
        (&pool_size)[0..1],
    );

    const cpu_to_gpu = memory.cpuToGpu();
    for (&self.param_buffers) |*buf| {
        buf.* = try cpu_to_gpu.alignedAlloc(u8, .fromByteUnits(16), @sizeOf(SkyParams));
    }

    self.updateParamDescriptors();
    return self;
}

pub fn deinit(self: *SkyRenderer) void {
    for (&self.param_buffers) |*buf| {
        if (buf.len == 0) continue;
        self.memory.cpuToGpu().free(buf.*);
        buf.* = &.{};
    }
    core.destroyFrameDescriptorResources(self.dev, self.allocator, &self.vk_ctx.vkalloc, &self.descriptor_pool, &self.descriptor_sets_per_frame);
    core.destroyIfValid(self.dev, &self.pipeline, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.pipeline_layout, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.descriptor_set_layout, &self.vk_ctx.vkalloc);
}

fn updateParamDescriptors(self: *SkyRenderer) void {
    for (self.param_buffers, self.descriptor_sets_per_frame) |buf, set| {
        const info = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, buf.ptr);
        const buffer_info: vk.DescriptorBufferInfo = .{ .buffer = info.buffer, .offset = info.offset, .range = @sizeOf(SkyParams) };
        const write = core.bufferWriteDescriptorSet(set, 0, .storage_buffer, &buffer_info);
        self.dev.updateDescriptorSets((&write)[0..1], null);
    }
}

/// Recreates the pipeline for the current depth format. Called on init and swapchain recreate.
pub fn createPipelines(self: *SkyRenderer, depth_format: vk.Format, samples: vk.SampleCountFlags) !void {
    core.destroyIfValid(self.dev, &self.pipeline, &self.vk_ctx.vkalloc);

    const vert_module = try core.createShaderModule(self.vk_ctx, sky_vert_spv);
    defer self.dev.destroyShaderModule(vert_module, &self.vk_ctx.vkalloc);
    const frag_module = try core.createShaderModule(self.vk_ctx, sky_frag_spv);
    defer self.dev.destroyShaderModule(frag_module, &self.vk_ctx.vkalloc);

    self.pipeline = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = .{ .vertex = vert_module },
        .frag_module = frag_module,
        .color_formats = &.{self.vk_ctx.swapchain_format},
        .blend_attachments = &.{core.opaque_blend_attachment},
        .depth_format = depth_format,
        .layout = self.pipeline_layout,
        .samples = samples,
    });
}

/// Copies the given params into the current frame's `SkyParams` storage buffer before `record`.
pub fn uploadParams(self: *SkyRenderer, frame_idx: u32, params: *const SkyParams) void {
    @memcpy(self.param_buffers[frame_idx][0..@sizeOf(SkyParams)], std.mem.asBytes(params));
}

pub fn record(self: *SkyRenderer, ctx: *const RecordContext) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordSky" });
    defer zone.end();
    const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "sky" });
    defer gpu_zone.end();
    const cmd_buffer = ctx.cmd_buffer;
    const color_aspect: vk.ImageAspectFlags = .{ .color = true };
    const first_frame = ctx.frame_sequence == 0;
    const color_old_layout: vk.ImageLayout = if (first_frame) .undefined else .shader_read_only_optimal;
    const depth_old_layout: vk.ImageLayout = if (first_frame) .undefined else .depth_stencil_read_only_optimal;
    // The composite shader reads last frame's color. The depth tests and the transparent
    // shader read its depth. `depth_stencil_attachment_read` needs the fragment-test stages.
    const src_stage: vk.PipelineStageFlags2 = if (first_frame) .{ .top_of_pipe = true } else .{ .early_fragment_tests = true, .late_fragment_tests = true, .fragment_shader = true };
    const color_src_access: vk.AccessFlags2 = if (first_frame) .{} else .{ .shader_read = true };
    const depth_src_access: vk.AccessFlags2 = if (first_frame) .{} else .{ .depth_stencil_attachment_read = true, .shader_read = true };
    // The sky writes an MSAA attachment but never reads it, so the source is only the
    // previous frame's attachment write (top of pipe for frame 0's undefined layout).
    const color_write_stage: vk.PipelineStageFlags2 = if (first_frame) .{ .top_of_pipe = true } else .{ .color_attachment_output = true };
    const color_write_access: vk.AccessFlags2 = if (first_frame) .{} else .{ .color_attachment_write = true };
    const depth_write_stage: vk.PipelineStageFlags2 = if (first_frame) .{ .top_of_pipe = true } else .{ .early_fragment_tests = true, .late_fragment_tests = true };
    const depth_write_access: vk.AccessFlags2 = if (first_frame) .{} else .{ .depth_stencil_attachment_write = true };

    const use_msaa = ctx.msaa_color_view != null and ctx.color_resolve_view != null and ctx.msaa_sample_count > 1;
    const use_msaa_depth = ctx.msaa_depth_view != null and ctx.depth_resolve_view != null and ctx.msaa_sample_count > 1;
    var pre_barriers: [4]vk.ImageMemoryBarrier2 = undefined;
    pre_barriers[0] = core.makeImageBarrier2(ctx.color_image, color_old_layout, .color_attachment_optimal, src_stage, color_src_access, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, color_aspect);
    pre_barriers[1] = core.makeImageBarrier2(ctx.depth_image, depth_old_layout, .depth_stencil_attachment_optimal, src_stage, depth_src_access, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_write = true }, ctx.depth_aspect_mask);
    var barrier_count: usize = 2;
    if (use_msaa) {
        pre_barriers[barrier_count] = core.makeImageBarrier2(ctx.msaa_color_image.?, if (first_frame) .undefined else .color_attachment_optimal, .color_attachment_optimal, color_write_stage, color_write_access, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, color_aspect);
        barrier_count += 1;
    }
    if (use_msaa_depth) {
        pre_barriers[barrier_count] = core.makeImageBarrier2(ctx.msaa_depth_image.?, if (first_frame) .undefined else .depth_stencil_attachment_optimal, .depth_stencil_attachment_optimal, depth_write_stage, depth_write_access, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_write = true }, ctx.depth_aspect_mask);
        barrier_count += 1;
    }
    core.pipelineBarrier(cmd_buffer, self.dev, vk.ImageMemoryBarrier2, pre_barriers[0..barrier_count]);

    // A fullscreen triangle with blending disabled writes every pixel, so the color load
    // is dead. Skip the clear.
    const color_attachment = if (use_msaa) core.renderingAttachmentColorResolve(ctx.msaa_color_view.?, ctx.color_resolve_view.?, .dont_care, .{ 0.0, 0.0, 0.0, 1.0 }) else core.renderingAttachmentColor(ctx.color_view, .dont_care, .{ 0.0, 0.0, 0.0, 1.0 });
    const depth_attachment = if (use_msaa_depth) core.renderingAttachmentDepthResolve(ctx.msaa_depth_view.?, ctx.depth_resolve_view.?, .depth_stencil_attachment_optimal, .clear, 0.0, ctx.depth_resolve_mode) else core.renderingAttachmentDepth(ctx.depth_view, .depth_stencil_attachment_optimal, .clear, 0.0);
    self.dev.cmdBeginRendering(cmd_buffer, &core.renderingInfo(ctx.extent, &.{color_attachment}, &depth_attachment));

    self.dev.cmdBindPipeline(cmd_buffer, .graphics, self.pipeline);
    core.setDynamicState(self.dev, cmd_buffer, ctx.extent, .{}, .{ .compare_op = .always, .write = false });

    const desc_set: vk.DescriptorSet = self.descriptor_sets_per_frame[ctx.frame_idx];
    self.dev.cmdBindDescriptorSets(cmd_buffer, .graphics, self.pipeline_layout, 0, (&desc_set)[0..1], null);
    self.dev.cmdDraw(cmd_buffer, core.fullscreen_triangle_vertices, 1, 0, 0);

    self.dev.cmdEndRendering(cmd_buffer);
}

test {
    std.testing.refAllDecls(@This());
}

fn initTest(allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *gpu.GpuMemory) !void {
    var sky = try SkyRenderer.init(allocator, vk_ctx, memory);
    sky.deinit();
}

test "assembleParams ray matches the inverse view-projection" {
    const zm = @import("zm");

    const fov = std.math.degreesToRadians(70.0);
    const aspect: f32 = 1.6;
    const near: f32 = 0.01;
    const inv_tan: f32 = 1.0 / @tan(fov / 2.0);
    const fronts: [5]@Vector(3, f32) = .{
        .{ 0.0, 0.0, 1.0 },
        .{ 0.5, 0.3, -0.8 },
        .{ -0.7, 0.6, 0.2 },
        .{ 0.3, 0.95, 0.1 },
        .{ 1e-4, 0.99999999, -2e-4 },
    };
    const ndcs: [9][2]f32 = .{
        .{ -1, -1 },    .{ 1, -1 },     .{ -1, 1 },    .{ 1, 1 },       .{ 0, 0 },
        .{ 0.5, -0.3 }, .{ -0.7, 0.9 }, .{ 0.9, 0.1 }, .{ -0.4, -0.8 },
    };

    for (fronts) |front| {
        const front_n = normalize3(front);
        const frame_sky = assembleParams(std.testing.io, SkyConfig.default(), front_n, aspect, fov, 300.0);

        const proj: zm.Mat4f = .{ .data = .{
            .{ inv_tan / aspect, 0.0, 0.0, 0.0 },
            .{ 0.0, -inv_tan, 0.0, 0.0 },
            .{ 0.0, 0.0, 0.0, near },
            .{ 0.0, 0.0, -1.0, 0.0 },
        } };
        const view = zm.Mat4f.lookAtRH(
            .{ .data = .{ 0.0, 0.0, 0.0 } },
            .{ .data = front_n },
            .{ .data = .{ 0.0, 1.0, 0.0 } },
        );
        const inv = try proj.multiply(view).inverse();

        for (ndcs) |ndc| {
            const clip: @Vector(4, f32) = .{ ndc[0], ndc[1], 1.0, 1.0 };
            var world: [4]f32 = undefined;
            for (inv.data, 0..) |row_values, row| world[row] = @reduce(.Add, @as(@Vector(4, f32), row_values) * clip);
            const ref: @Vector(3, f32) = .{ world[0] / world[3], world[1] / world[3], world[2] / world[3] };
            const ref_dir = normalize3(ref);

            const cf = frame_sky.params.camera_front;
            const cs = frame_sky.params.camera_side;
            const cu = frame_sky.params.camera_up;
            var basis: @Vector(3, f32) = .{ cf[0], cf[1], cf[2] };
            basis += @as(@Vector(3, f32), .{ cs[0], cs[1], cs[2] }) * @as(@Vector(3, f32), @splat(ndc[0] * frame_sky.params.tan_factor));
            basis -= @as(@Vector(3, f32), .{ cu[0], cu[1], cu[2] }) * @as(@Vector(3, f32), @splat(ndc[1] * frame_sky.params.tan_half));
            const basis_dir = normalize3(basis);

            // Vectors are not iterable in a `for` loop, so index the lanes.
            inline for (0..3) |i| {
                try std.testing.expectApproxEqAbs(ref_dir[i], basis_dir[i], 1e-4);
            }
        }
    }
}

test "SkyRenderer init/deinit allocation failures" {
    // The test creates the window and context once outside the failing-allocator runs. wio's
    // global state does not survive OOM injection, so each run only exercises SkyRenderer.init.
    const wio_mod = @import("wio");
    try wio_mod.init(.{ .allocator = std.testing.allocator, .io = std.testing.io, .eventFn = wio_mod.EventQueue.eventFn });
    defer wio_mod.deinit();
    var events: wio_mod.EventQueue = .empty;
    defer events.deinit();
    var window = try wio_mod.Window.create(.{ .title = "test", .event_fn_data = &events });
    defer window.destroy();
    const vk_ctx = try VulkanContext.init(std.testing.allocator, &window);
    defer vk_ctx.deinit(std.testing.io);
    var memory: gpu.GpuMemory = undefined;
    try memory.init(std.testing.io, std.testing.allocator, vk_ctx);
    defer memory.deinit();

    try std.testing.checkAllAllocationFailures(std.testing.allocator, initTest, .{ vk_ctx, &memory });
}
