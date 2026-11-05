const std = @import("std");

const generator_api = @import("generators/generator_api.zig");
const World = @import("World.zig");

const ConfigTree = generator_api.ConfigTree;

/// A loaded generator shared library and its resolved exports.
pub const Generator = struct {
    lib: std.DynLib,
    /// Copy of the library's info. Its strings point into the library, which stays open.
    info: generator_api.GeneratorInfo,
    api: *const generator_api.GeneratorApi,

    /// Path of the file that holds this generator's config tree:
    /// `<lowercased name>_generator.zon` in the config directory.
    fn configPath(self: *const Generator, allocator: std.mem.Allocator, config_dir: []const u8) ![]const u8 {
        const lower_name = try std.ascii.allocLowerString(allocator, self.info.name);
        defer allocator.free(lower_name);
        return allocator.print("{s}/{s}_generator.zon", .{ config_dir, lower_name });
    }

    /// Loads the generator config tree from disk. A missing file uses defaults.
    pub fn loadConfig(self: *Generator, allocator: std.mem.Allocator, io: std.Io, config_dir: []const u8) !*ConfigTree {
        const path = try self.configPath(allocator, config_dir);
        defer allocator.free(path);

        const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only, .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => return self.defaultConfig(allocator) orelse return error.OutOfMemory,
            else => return err,
        };
        defer file.close(io);

        const stat = try file.stat(io);
        // `config_from_zon` takes a sentinel slice, so the buffer keeps a zero byte after the last one.
        const bytes = try allocator.alloc(u8, stat.size + 1);
        defer allocator.free(bytes);
        var buffer: [1024]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try reader.interface.readSliceAll(bytes[0..stat.size]);
        bytes[stat.size] = 0;

        if (self.api.config_from_zon(&allocator, bytes[0..stat.size].ptr, stat.size)) |tree| return tree;
        // A silent fallback would be re-saved over the user file on next boot.
        std.log.err("generator {s}: invalid config {s}", .{ self.info.name, path });
        return error.InvalidConfig;
    }

    pub fn presetCount(self: *const Generator) usize {
        return self.api.preset_count();
    }
    pub fn presetName(self: *const Generator, index: usize) []const u8 {
        return self.api.preset_name(index).*;
    }

    pub fn defaultPresetIndex(self: *const Generator) usize {
        return self.api.preset_default_index();
    }
    pub fn presetConfig(self: *const Generator, allocator: std.mem.Allocator, index: usize) ?*ConfigTree {
        return self.api.preset_config(&allocator, index);
    }

    pub fn defaultConfig(self: *const Generator, allocator: std.mem.Allocator) ?*ConfigTree {
        return self.presetConfig(allocator, self.defaultPresetIndex());
    }

    pub fn saveConfig(self: *Generator, allocator: std.mem.Allocator, io: std.Io, config_dir: []const u8, tree: *ConfigTree) !void {
        const path = try self.configPath(allocator, config_dir);
        defer allocator.free(path);

        // Replace atomically, so a failed emit keeps the previous config.
        const tmp_path = try allocator.print("{s}.tmp", .{path});
        defer allocator.free(tmp_path);

        {
            // The temp file closes before the rename replaces the config.
            const file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .lock = .exclusive });
            defer file.close(io);
            errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

            var buffer: [512]u8 = undefined;
            var writer = file.writer(io, &buffer);
            try generator_api.emitZon(&writer.interface, tree);
            try writer.end();
        }
        try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
    }
};

/// Loads every generator shared library found in `dir`.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    generators: std.ArrayList(Generator) = .empty,

    /// A missing directory gives an empty registry. The registry logs and skips
    /// each library that fails to load.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Registry {
        var registry: Registry = .{ .allocator = allocator };
        errdefer registry.deinit();

        var dir_handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return registry,
            else => return err,
        };
        defer dir_handle.close(io);

        var it = dir_handle.iterate();
        while (try it.next(io)) |entry| {
            // Generators are .generator shared libraries (Linux only). Skip other
            // files (configs, READMEs) so that they do not cause load errors.
            if (!std.mem.endsWith(u8, entry.name, ".generator")) continue;
            const path = try std.Io.Dir.path.join(allocator, &.{ dir, entry.name });
            defer allocator.free(path);
            registry.loadGenerator(path) catch |err|
                std.log.err("failed to load generator {s}: {s}", .{ path, @errorName(err) });
        }
        return registry;
    }

    fn loadGenerator(self: *Registry, path: []const u8) !void {
        var lib = try std.DynLib.open(path);
        errdefer lib.close();

        const api = lib.lookup(*const generator_api.GeneratorApi, generator_api.api_export_name) orelse
            return error.MissingExport;
        const info = api.info().*;
        if (!generator_api.apiCompatible(info.api_version)) {
            std.log.warn("generator {s} api version {} incompatible with host {}", .{ path, info.api_version, generator_api.ApiVersion });
            return error.ApiVersionMismatch;
        }

        try self.generators.append(self.allocator, .{ .lib = lib, .info = info, .api = api });
        std.log.info("loaded generator {s} v{d}", .{ info.name, info.version });
    }

    pub fn deinit(self: *Registry) void {
        for (self.generators.items) |*generator| generator.lib.close();
        self.generators.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn findByName(self: *Registry, name: []const u8) ?*Generator {
        for (self.generators.items) |*generator| {
            if (std.mem.eql(u8, generator.info.name, name)) return generator;
        }
        return null;
    }
};

/// Generator instance with its live config tree. Teardown runs through `source`.
pub const GeneratorInstance = struct {
    generator: *Generator,
    instance: *anyopaque,
    config: *ConfigTree,
    allocator: std.mem.Allocator,
    source: World.ChunkSource,
    config_dir: []const u8,

    /// Frees the tree and path only. The world owns the generator itself.
    pub fn deinit(self: *GeneratorInstance) void {
        generator_api.free(self.allocator, self.config);
        self.allocator.free(self.config_dir);
        self.* = undefined;
    }

    pub fn saveConfig(self: *GeneratorInstance, io: std.Io) !void {
        try self.generator.saveConfig(self.allocator, io, self.config_dir, self.config);
    }
};

test {
    std.testing.refAllDecls(@This());
}
