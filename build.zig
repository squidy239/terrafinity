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
        out: []const u8,
        src: []const u8,
        deps: []const []const u8 = &.{},
    };

    const meshlet_glsl = "src/Renderer/vulkan/chunk_renderer/meshlet.glsl";
    const occlusion_glsl = "src/Renderer/vulkan/occlusion/occlusion.glsl";
    const shadow_glsl = "src/Renderer/vulkan/shadow/shadow.glsl";
    const shaders = [_]ShaderDef{
        .{ .name = "chunk_task", .out = "chunk_task.spv", .src = "src/Renderer/vulkan/chunk_renderer/chunk.task", .deps = &.{ meshlet_glsl, occlusion_glsl } },
        .{ .name = "chunk_mesh", .out = "chunk_mesh.spv", .src = "src/Renderer/vulkan/chunk_renderer/chunk.mesh", .deps = &.{meshlet_glsl} },
        .{ .name = "instance_cull", .out = "instance_cull.spv", .src = "src/Renderer/vulkan/chunk_renderer/instance_cull.comp", .deps = &.{ meshlet_glsl, occlusion_glsl } },
        .{ .name = "list_finalize", .out = "list_finalize.spv", .src = "src/Renderer/vulkan/chunk_renderer/list_finalize.comp", .deps = &.{meshlet_glsl} },
        .{ .name = "frag", .out = "fragshader.spv", .src = "src/Renderer/vulkan/chunk_renderer/fragshader.frag", .deps = &.{ meshlet_glsl, shadow_glsl } },
        .{ .name = "trans_frag", .out = "transparent_frag.spv", .src = "src/Renderer/vulkan/chunk_renderer/transparent_frag.frag", .deps = &.{ meshlet_glsl, shadow_glsl } },
        .{ .name = "comp_vert", .out = "composite_vert.spv", .src = "src/Renderer/vulkan/composite_vert.vert" },
        .{ .name = "comp_frag", .out = "composite_frag.spv", .src = "src/Renderer/vulkan/composite_frag.frag" },
        .{ .name = "depth_pyramid", .out = "depth_pyramid.spv", .src = "src/Renderer/vulkan/occlusion/depth_pyramid.comp" },
        .{ .name = "sky_vert", .out = "sky_vert.spv", .src = "src/Renderer/vulkan/sky/sky.vert" },
        .{ .name = "sky_frag", .out = "sky_frag.spv", .src = "src/Renderer/vulkan/sky/sky.frag" },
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
        cmd.addDirectoryArg2(b.path("src/Renderer/vulkan/chunk_renderer"), .{ .prefix = "-I" });
        const out = cmd.addOutputFileArg2(def.out, .{ .prefix = "-o" });
        cmd.addFileArg2(b.path(def.src), .{});
        for (def.deps) |dep| cmd.addFileInput(b.path(dep));
        exe.root_module.addAnonymousImport(b.fmt("{s}_spv", .{def.name}), .{ .root_source_file = out });
    }

    inline for (comptime std.enums.values(GeneratorKind)) |kind| {
        const kind_name = @tagName(kind);
        const generator = b.addLibrary(.{
            .name = kind_name ++ "_generator",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/generator_root.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = sanitize_thread,
            }),
            .use_llvm = use_llvm,
        });
        const generator_options = b.addOptions();
        generator_options.addOption(GeneratorKind, "generator", kind);
        generator.root_module.addOptions("generator_select", generator_options);
        configureModule(&deps, generator.root_module);
        exe.step.dependOn(&b.addInstallFileWithDir(
            generator.getEmittedBin(),
            .{ .custom = "generators" },
            kind_name ++ ".generator",
        ).step);
        exe.root_module.addAnonymousImport(kind_name ++ "_generator_bin", .{
            .root_source_file = generator.getEmittedBin(),
        });
    }

    const default_textures = comptime blk: {
        var textures: []const [:0]const u8 = &.{};
        for (@typeInfo(Block).@"enum".field_names) |field_name| {
            if (!@field(Block, field_name).isVisible()) continue;
            textures = textures ++ .{@embedFile("packs/default/blocks/" ++ field_name ++ ".png")};
        }
        break :blk textures;
    };

    var textures_options: *std.Build.Step.Options = .create(b);
    textures_options.addOption([]const [:0]const u8, "default", default_textures);
    exe.root_module.addOptions("textures", textures_options);

    var materials_options: *std.Build.Step.Options = .create(b);
    materials_options.addOption([]const u8, "default", @embedFile("packs/default/blocks/materials.zon"));
    exe.root_module.addOptions("materials", materials_options);

    var build_options: *std.Build.Step.Options = .create(b);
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

    const tests = b.addTest(.{
        .root_module = root_module,
        .use_llvm = use_llvm,
        .filters = b.option([]const []const u8, "test_filter", "Only run tests whose name contains the given substrings") orelse &.{},
    });

    tests.root_module.addCSourceFile(.{
        .file = b.path("sanitizer_stubs.c"),
        .flags = &.{"-fno-sanitize-coverage=trace-cmp,trace-div,trace-gep,trace-pc,trace-pc-guard,indirect-calls"},
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Each kind builds `<kind>_generator`, installed as `<kind>.generator` and embedded as `<kind>_generator_bin`.
const GeneratorKind = enum { terrain, planet, voxelgame, sponge, fractal };

const Deps = struct {
    rocksdb: *std.Build.Module,
    obj: *std.Build.Module,
    tracy: *std.Build.Module,
    tracy_options: *std.Build.Module,
    wio: *std.Build.Module,
    dvui: *std.Build.Module,
    dvui_vulkan_renderer: *std.Build.Module,
    vk: *std.Build.Module,
    zignal: *std.Build.Module,
    zm: *std.Build.Module,
    fastnoise: *std.Build.Module,
};

fn createDependencies(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sanitize: ThreadSanitizeMode,
    tracy_enabled: bool,
) Deps {
    const dep_rocksdb = b.dependency("rocksdb", .{
        .enable_zstd = true,
        .enable_lz4 = true,
        .target = target,
        .optimize = switch (optimize) {
            .debug, .safe => std.lang.Optimize.safe,
            .fast => .fast,
            .small => .small,
        },
        .sanitize_thread = sanitize == .Full,
    });
    const rocksdb_mod = dep_rocksdb.module("bindings");
    rocksdb_mod.single_threaded = false;

    const obj_mod = b.dependency("obj", .{
        .target = target,
        .optimize = optimize,
    }).module("obj");

    const tracy = b.dependency("tracy", .{
        .target = target,
        .optimize = optimize,
    });
    const tracy_mod = tracy.module("tracy");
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
        .tvg = true,
        .backend = .custom,
    });
    const dvui_mod = dvui_dep.module("dvui");

    const vulkan_headers = b.dependency("vulkan_headers", .{});
    const registry = vulkan_headers.path("registry/vk.xml");
    const vk_gen = b.dependency("vulkan", .{}).artifact("vulkan-zig-generator");
    const vk_generate_cmd = b.addRunArtifact(vk_gen);
    vk_generate_cmd.addFileArg(registry);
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

    const zm_mod = b.dependency("zm", .{
        .target = target,
        .optimize = optimize,
    }).module("zm");

    const fastnoise_mod = b.addModule("fastnoise", .{
        .root_source_file = b.path("src/libs/fastnoise.zig"),
        .target = target,
        .optimize = optimize,
    });

    return .{
        .rocksdb = rocksdb_mod,
        .obj = obj_mod,
        .tracy = tracy_mod,
        .tracy_options = tracy_options_mod,
        .wio = wio_mod,
        .dvui = dvui_mod,
        .dvui_vulkan_renderer = dvui_vulkan_renderer_mod,
        .vk = vulkan_zig_mod,
        .zignal = zignal_mod,
        .zm = zm_mod,
        .fastnoise = fastnoise_mod,
    };
}

fn configureModule(deps: *const Deps, mod: *std.Build.Module) void {
    mod.addImport("rocksdb", deps.rocksdb);
    mod.addImport("obj", deps.obj);
    mod.addImport("tracy", deps.tracy);
    mod.addImport("tracy_options", deps.tracy_options);
    mod.addImport("wio", deps.wio);
    mod.addImport("dvui", deps.dvui);
    mod.addImport("dvui_vulkan_renderer", deps.dvui_vulkan_renderer);
    mod.addImport("vk", deps.vk);
    mod.addImport("zignal", deps.zignal);
    mod.addImport("zm", deps.zm);
    mod.addImport("fastnoise", deps.fastnoise);
    mod.addImport("vulkan", deps.vk);
}
