const std = @import("std");

/// Parses a zon file into `T` and ignores unknown fields. Results, partial results and parse
/// diagnostics live in `arena`, which the caller discards whole, also when the parse fails.
/// Scratch allocations come from `gpa`.
pub fn loadZon(comptime T: type, io: std.Io, file: std.Io.File, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator) !T {
    const stat = try file.stat(io);
    var buf: [1024]u8 = undefined;
    var reader = file.reader(io, &buf);
    const source = try gpa.allocSentinel(u8, stat.size, 0);
    defer gpa.free(source);
    try reader.interface.readSliceAll(source);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return parseZon(T, gpa, arena, source, &diagnostics) catch |err| {
        if (err == error.ParseZon) diagnostics.log(@typeName(T));
        return err;
    };
}

/// `loadZon` for a source already in memory. `diagnostics` lives in `arena`.
fn parseZon(comptime T: type, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, source: [:0]const u8, diagnostics: *std.zon.parse.Diagnostics) !T {
    @setEvalBranchQuota(100000000);
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = diagnostics,
        .ignore_unknown_fields = true,
    });
}

/// Serializes `value` as zon into `sub_path`, replacing the file under an exclusive lock.
pub fn saveZon(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, value: anytype) !void {
    const file = try dir.createFile(io, sub_path, .{ .lock = .exclusive });
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try std.zon.stringify.serialize(value, .{}, &writer.interface);
    try writer.end();
}

pub const PackDir = struct {
    path: []u8,
    dir: std.Io.Dir,
    /// True for the built-in pack, whose directory `openPackDir` creates when absent.
    is_default: bool,
};

/// Opens a subdirectory of the selected texture pack, creating it for the built-in
/// `default` pack so its contents can be authored in place. The returned `path`
/// must be freed by the caller.
pub fn openPackDir(io: std.Io, allocator: std.mem.Allocator, selected_pack: []const u8, comptime subdir: []const u8) !PackDir {
    const pack_path = try allocator.print("packs/{s}/{s}/", .{ selected_pack, subdir });
    errdefer allocator.free(pack_path);
    const is_default = std.mem.eql(u8, selected_pack, "default");
    const dir = if (is_default)
        try std.Io.Dir.cwd().createDirPathOpen(io, pack_path, .{ .open_options = .{ .iterate = true } })
    else
        try std.Io.Dir.cwd().openDir(io, pack_path, .{ .iterate = true });
    return .{ .path = pack_path, .dir = dir, .is_default = is_default };
}

/// Joins the fields of `enums` into one exhaustive enum backed by `Tag`, numbering
/// the values sequentially in argument order. A name in more than one input fails
/// to compile.
pub fn joinEnums(comptime Tag: type, comptime enums: []const type) type {
    return comptime blk: {
        var total: usize = 0;
        for (enums) |E| total += @typeInfo(E).@"enum".field_names.len;

        var names: [total][]const u8 = undefined;
        var values: [total]Tag = undefined;
        var i: usize = 0;
        for (enums) |E| {
            for (@typeInfo(E).@"enum".field_names) |name| {
                names[i] = name;
                values[i] = @intCast(i);
                i += 1;
            }
        }
        break :blk @Enum(Tag, .exhaustive, &names, &values);
    };
}

const TestZon = struct {
    mode: enum { fast, slow } = .fast,
    name: []const u8 = "",
};

test "parseZon frees diagnostics of a failed parse with its arena" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    try std.testing.expectError(error.ParseZon, parseZon(TestZon, std.testing.allocator, &arena, ".{ .mode = .medium, .name = \"x\" }", &diagnostics));
    try std.testing.expect(diagnostics.errors.len > 0);
}

fn parseZonAllocFree(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try parseZon(TestZon, gpa, &arena, ".{ .mode = .slow, .name = \"x\" }", &diagnostics);
    try std.testing.expectEqualStrings("x", parsed.name);
}

test "parseZon checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseZonAllocFree, .{});
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
