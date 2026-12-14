const std = @import("std");

const dvui = @import("dvui");
const tracy_options = @import("tracy_options");

const Block = @import("src/world/Block.zig").Block;

const ThreadSanitizeMode = enum {
    None,
    Normal,
    Full,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tracy_enabled = b.option(bool, "tracy", "Build with Tracy support.") orelse false;

    const sanitize = b.option(ThreadSanitizeMode, "sanitize_thread", "Enable thread sanitizer") orelse .None;
    const test_play = b.option(u32, "test_play", "Run test play") orelse null;
    const screenshot_after = b.option(u32, "screenshot_after", "Automatically take a screenshot after N seconds (like test_play)") orelse null;

    const shader_base_cmd = .{
        "glslc",
        "--target-env=vulkan1.3",
        "-O",
        if (optimize == .debug) "-g" else "-Werror",
    };

    const ShaderDef = struct {
        name: []const u8,
        src: []const u8,
        deps: []const []const u8 = &.{},
    };

    const meshlet_glsl = "src/Renderer/vulkan/chunk_renderer/meshlet.glsl";
    const occlusion_glsl = "src/Renderer/vulkan/occlusion/occlusion.glsl";
    const shadow_glsl = "src/Renderer/vulkan/shadow/shadow.glsl";
    const sky_glsl = "src/Renderer/vulkan/sky/sky.glsl";
    const water_glsl = "src/Renderer/vulkan/chunk_renderer/water.glsl";
    const clouds_glsl = "src/Renderer/vulkan/chunk_renderer/clouds.glsl";
    const shaders = [_]ShaderDef{
        .{ .name = "clouds_comp", .src = "src/Renderer/vulkan/chunk_renderer/clouds.comp", .deps = &.{ meshlet_glsl, clouds_glsl } },
        .{ .name = "clouds_task", .src = "src/Renderer/vulkan/chunk_renderer/clouds.task", .deps = &.{ meshlet_glsl, clouds_glsl, occlusion_glsl } },
        .{ .name = "clouds_mesh", .src = "src/Renderer/vulkan/chunk_renderer/clouds.mesh", .deps = &.{ meshlet_glsl, clouds_glsl } },
        .{ .name = "chunk_task", .src = "src/Renderer/vulkan/chunk_renderer/chunk.task", .deps = &.{ meshlet_glsl, occlusion_glsl } },
        .{ .name = "chunk_mesh", .src = "src/Renderer/vulkan/chunk_renderer/chunk.mesh", .deps = &.{meshlet_glsl} },
        .{ .name = "grass_task", .src = "src/Renderer/vulkan/chunk_renderer/grass.task", .deps = &.{ meshlet_glsl, occlusion_glsl } },
        .{ .name = "grass_mesh", .src = "src/Renderer/vulkan/chunk_renderer/grass.mesh", .deps = &.{meshlet_glsl} },
        .{ .name = "grass_wind", .src = "src/Renderer/vulkan/chunk_renderer/grass_wind.comp", .deps = &.{meshlet_glsl} },
        .{ .name = "instance_cull", .src = "src/Renderer/vulkan/chunk_renderer/instance_cull.comp", .deps = &.{ meshlet_glsl, occlusion_glsl } },
        .{ .name = "list_finalize", .src = "src/Renderer/vulkan/chunk_renderer/list_finalize.comp", .deps = &.{meshlet_glsl} },
        .{ .name = "voxelize", .src = "src/Renderer/vulkan/chunk_renderer/voxelize.comp", .deps = &.{meshlet_glsl} },
        .{ .name = "frag", .src = "src/Renderer/vulkan/chunk_renderer/fragshader.frag", .deps = &.{ meshlet_glsl, shadow_glsl, clouds_glsl, sky_glsl } },
        .{ .name = "trans_frag", .src = "src/Renderer/vulkan/chunk_renderer/transparent_frag.frag", .deps = &.{ meshlet_glsl, shadow_glsl, sky_glsl, water_glsl, clouds_glsl } },
        .{ .name = "comp_vert", .src = "src/Renderer/vulkan/composite_vert.vert" },
        .{ .name = "comp_frag", .src = "src/Renderer/vulkan/composite_frag.frag", .deps = &.{ meshlet_glsl, shadow_glsl, sky_glsl, water_glsl, clouds_glsl } },
        .{ .name = "depth_pyramid", .src = "src/Renderer/vulkan/occlusion/depth_pyramid.comp" },
        .{ .name = "sky_vert", .src = "src/Renderer/vulkan/sky/sky.vert" },
        .{ .name = "sky_frag", .src = "src/Renderer/vulkan/sky/sky.frag", .deps = &.{sky_glsl} },
    };

    const sanitize_thread = sanitize != .None;
    const use_llvm: ?bool = if (tracy_enabled) true else null;

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
    });

    const deps = createDependencies(b, target, optimize, sanitize, tracy_enabled);
    configureModule(&deps, root_module);

    const exe = b.addExecutable(.{
        .name = "terrafinity",
        .root_module = root_module,
        .use_llvm = use_llvm,
    });

    for (shaders) |def| {
        const cmd = b.addSystemCommand(&shader_base_cmd);
        cmd.addDirectoryArg2(b.path("src/Renderer/vulkan/shadow"), .{ .prefix = "-I" });
        cmd.addDirectoryArg2(b.path("src/Renderer/vulkan/occlusion"), .{ .prefix = "-I" });
        cmd.addDirectoryArg2(b.path("src/Renderer/vulkan/sky"), .{ .prefix = "-I" });
        const out = cmd.addOutputFileArg2(def.name, .{ .prefix = "-o" });
        cmd.addFileArg(b.path(def.src));
        for (def.deps) |dep| cmd.addFileInput(b.path(dep));
        exe.root_module.addAnonymousImport(b.fmt("{s}_spv", .{def.name}), .{ .root_source_file = out });
    }

    inline for (std.enums.values(GeneratorKind)) |kind| {
        const kind_name = @tagName(kind);
        const generator = b.addLibrary(.{
            .name = kind_name ++ "_generator",
            .linkage = .dynamic,
            .root_module = createGeneratorModule(b, &deps, target, optimize, sanitize_thread, kind),
            .use_llvm = use_llvm,
        });
        const bin = generator.getEmittedBin();
        exe.step.dependOn(&b.addInstallFileWithDir(
            bin,
            .{ .custom = "generators" },
            kind_name ++ ".generator",
        ).step);
        exe.root_module.addAnonymousImport(kind_name ++ "_generator_bin", .{ .root_source_file = bin });
    }

    const default_textures = comptime blk: {
        var textures: []const [:0]const u8 = &.{};
        for (@typeInfo(Block).@"enum".field_names) |field_name| {
            if (!@field(Block, field_name).isTextured()) continue;
            textures = textures ++ .{@embedFile("packs/default/blocks/" ++ field_name ++ ".png")};
        }
        break :blk textures;
    };

    const textures_options: *std.Build.Step.Options = .create(b);
    textures_options.addOption([]const [:0]const u8, "default", default_textures);
    exe.root_module.addOptions("textures", textures_options);

    const materials_options: *std.Build.Step.Options = .create(b);
    materials_options.addOption([]const u8, "default", @embedFile("packs/default/blocks/materials.zon"));
    exe.root_module.addOptions("materials", materials_options);

    // The default pack's voxelized models, written to disk when missing like its textures.
    const models_options: *std.Build.Step.Options = .create(b);
    models_options.addOption([]const u8, "rolling_cube", @embedFile("packs/default/models/rolling_cube.glb"));
    models_options.addOption([]const u8, "player", @embedFile("packs/default/models/player.glb"));
    exe.root_module.addOptions("models", models_options);

    // The default pack's moon texture, written to disk when missing.
    const sky_assets_options: *std.Build.Step.Options = .create(b);
    sky_assets_options.addOption([]const u8, "moon", @embedFile("packs/default/moon.png"));
    exe.root_module.addOptions("sky_assets", sky_assets_options);

    const build_options: *std.Build.Step.Options = .create(b);
    build_options.addOption(?u32, "test_play", test_play);
    build_options.addOption(?u32, "screenshot_after", screenshot_after);
    build_options.addOption(bool, "sanitize_thread", sanitize_thread);
    exe.root_module.addOptions("options", build_options);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_filters = b.option([]const []const u8, "test_filter", "Only run tests whose name contains the given substrings") orelse &.{};

    const tests = b.addTest(.{
        .root_module = root_module,
        .use_llvm = use_llvm,
        .filters = test_filters,
    });

    tests.root_module.addCSourceFile(.{
        .file = b.path("sanitizer_stubs.c"),
        .flags = &.{"-fno-sanitize-coverage=trace-cmp,trace-div,trace-gep,trace-pc,trace-pc-guard,indirect-calls"},
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Generator tests are only reachable from generator_root.zig, which the exe never imports.
    inline for (std.enums.values(GeneratorKind)) |kind| {
        const generator_tests = b.addTest(.{
            .root_module = createGeneratorModule(b, &deps, target, optimize, sanitize_thread, kind),
            .use_llvm = use_llvm,
            .filters = test_filters,
        });
        test_step.dependOn(&b.addRunArtifact(generator_tests).step);
    }
    // A module's tests are not part of the artifacts that import it.
    const fastnoise_tests = b.addTest(.{ .root_module = deps.fastnoise, .use_llvm = use_llvm, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(fastnoise_tests).step);

    const bench = b.addTest(.{ .root_module = root_module, .use_llvm = use_llvm, .filters = &.{"benchmark mesh"} });
    const bench_run = b.addRunArtifact(bench);
    // Mesher.zig skips its benchmarks unless the environment sets this.
    bench_run.setEnvironmentVariable("TERRAFINITY_BENCH", "1");
    b.step("bench", "Run mesher benchmarks").dependOn(&bench_run.step);
}

/// Each kind builds `<kind>_generator`, installed as `<kind>.generator` and embedded as `<kind>_generator_bin`.
const GeneratorKind = enum { terrain, planet, voxelgame, sponge, fractal };

/// Root module for one generator: `generator_root.zig` with that kind's `generator_select` options.
fn createGeneratorModule(
    b: *std.Build,
    deps: *const Deps,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sanitize_thread: bool,
    kind: GeneratorKind,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/generator_root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
    });
    const generator_options = b.addOptions();
    generator_options.addOption(GeneratorKind, "generator", kind);
    mod.addOptions("generator_select", generator_options);
    configureModule(deps, mod);
    return mod;
}

const Deps = struct {
    rocksdb: *std.Build.Module,
    tracy: *std.Build.Module,
    tracy_options: *std.Build.Module,
    wio: *std.Build.Module,
    dvui: *std.Build.Module,
    dvui_vulkan_renderer: *std.Build.Module,
    vk: *std.Build.Module,
    zignal: *std.Build.Module,
    zlg: *std.Build.Module,
    zgm: *std.Build.Module,
    zgltf: *std.Build.Module,
    fastnoise: *std.Build.Module,
};

fn createDependencies(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sanitize: ThreadSanitizeMode,
    tracy_enabled: bool,
) Deps {
    const rocksdb_mod = b.dependency("rocksdb", .{
        .enable_zstd = true,
        .enable_lz4 = true,
        .target = target,
        .optimize = switch (optimize) {
            .debug, .safe, .fast => std.lang.Optimize.fast,
            .small => .small,
        },
        .sanitize_thread = sanitize == .Full,
    }).module("bindings");
    rocksdb_mod.single_threaded = false;

    const zgltf_mod = b.dependency("zgltf", .{
        .target = target,
        .optimize = optimize,
    }).module("zgltf");

    const tracy_mod = b.dependency("tracy", .{
        .target = target,
        .optimize = optimize,
    }).module("tracy");
    const tracy_defs: tracy_options.Defs = .{
        .TRACY_ENABLE = tracy_enabled,
        .TRACY_ON_DEMAND = true,
    };
    const tracy_options_mod = b.dependency("tracy_options", tracy_defs.toArgs(.{
        .target = target,
        .optimize = optimize,
    })).module("tracy_options");

    const wio_mod = b.dependency("wio", .{
        .target = target,
        .optimize = optimize,
        .enable_opengl = false,
        .enable_vulkan = true,
        .win32_manifest = false,
    }).module("wio");

    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .libc = true,
        .@"stb-image" = true,
        .@"tree-sitter" = false,
        .backend = .custom,
    });
    const dvui_mod = dvui_dep.module("dvui");

    const vk_generate_cmd = b.addRunArtifact(b.dependency("vulkan", .{}).artifact("vulkan-zig-generator"));
    vk_generate_cmd.addFileArg(b.dependency("vulkan_headers", .{}).path("registry/vk.xml"));
    const vulkan_zig_mod = b.addModule("vk", .{
        .root_source_file = vk_generate_cmd.addOutputFileArg("vk.zig"),
    });
    const dvui_vulkan_renderer_mod = b.addModule("dvui_vulkan_renderer", .{
        .root_source_file = dvui_dep.path("src/backends/render/vulkan/renderer.zig"),
        .target = target,
        .optimize = optimize,
    });
    dvui_vulkan_renderer_mod.addImport("vk", vulkan_zig_mod);
    dvui_vulkan_renderer_mod.addImport("dvui", dvui_mod);
    addVulkanShaders(b, dvui_dep, dvui_vulkan_renderer_mod);

    const our_backend_mod = b.addModule("dvui_backend", .{
        .root_source_file = b.path("src/dvui_backend_wio.zig"),
        .target = target,
        .optimize = optimize,
    });
    our_backend_mod.addImport("wio", wio_mod);
    our_backend_mod.addImport("dvui", dvui_mod);
    our_backend_mod.addImport("vk", vulkan_zig_mod);
    our_backend_mod.addImport("dvui_vulkan_renderer", dvui_vulkan_renderer_mod);

    dvui.linkBackend(dvui_mod, our_backend_mod);

    const zignal_mod = b.dependency("zignal", .{
        .target = target,
        .optimize = optimize,
    }).module("zignal");

    const zm_dep = b.dependency("zm", .{
        .target = target,
        .optimize = optimize,
    });

    const fastnoise_mod = b.addModule("fastnoise", .{
        .root_source_file = b.path("src/libs/fastnoise.zig"),
        .target = target,
        .optimize = optimize,
    });

    return .{
        .rocksdb = rocksdb_mod,
        .zgltf = zgltf_mod,
        .tracy = tracy_mod,
        .tracy_options = tracy_options_mod,
        .wio = wio_mod,
        .dvui = dvui_mod,
        .dvui_vulkan_renderer = dvui_vulkan_renderer_mod,
        .vk = vulkan_zig_mod,
        .zignal = zignal_mod,
        .zlg = zm_dep.module("zlg"),
        .zgm = zm_dep.module("zgm"),
        .fastnoise = fastnoise_mod,
    };
}

/// Compiles dvui's Zig shaders to SPIR-V for the renderer's `@embedFile("dvui.vert.spv")` and `@embedFile("dvui.frag.spv")`.
fn addVulkanShaders(b: *std.Build, dvui_dep: *std.Build.Dependency, renderer_mod: *std.Build.Module) void {
    // spirv32: spirv64 would require PhysicalStorageBufferAddresses and Int64.
    const shader_target = b.resolveTargetQuery(.{ .cpu_arch = .spirv32, .os_tag = .vulkan, .cpu_model = .{ .explicit = &std.Target.spirv.cpu.generic }, .ofmt = .spirv });
    for ([_][]const u8{ "vert", "frag" }) |stage| {
        const obj = b.addObject(.{
            .name = b.fmt("dvui.{s}", .{stage}),
            .root_module = b.createModule(.{
                .root_source_file = dvui_dep.path(b.fmt("src/backends/render/vulkan/dvui.{s}.zig", .{stage})),
                .target = shader_target,
                .optimize = .ReleaseSmall,
            }),
            .use_llvm = false,
        });
        renderer_mod.addAnonymousImport(b.fmt("dvui.{s}.spv", .{stage}), .{ .root_source_file = obj.getEmittedBin() });
    }
}

fn configureModule(deps: *const Deps, mod: *std.Build.Module) void {
    mod.addImport("rocksdb", deps.rocksdb);
    mod.addImport("zgltf", deps.zgltf);
    mod.addImport("tracy", deps.tracy);
    mod.addImport("tracy_options", deps.tracy_options);
    mod.addImport("wio", deps.wio);
    mod.addImport("dvui", deps.dvui);
    mod.addImport("dvui_vulkan_renderer", deps.dvui_vulkan_renderer);
    mod.addImport("vk", deps.vk);
    mod.addImport("zignal", deps.zignal);
    mod.addImport("zlg", deps.zlg);
    mod.addImport("zgm", deps.zgm);
    mod.addImport("fastnoise", deps.fastnoise);
    mod.addImport("vulkan", deps.vk);
}
