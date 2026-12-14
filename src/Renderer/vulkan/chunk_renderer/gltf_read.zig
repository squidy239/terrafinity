//! Bounds-checked reading of a parsed `.glb` file. zgltf panics on malformed input and on accessor type mismatches,
//! so every accessor read goes through `elementBytes` instead of its iterators.

const std = @import("std");

const Gltf = @import("zgltf").Gltf;

/// One parsed `.glb` file, for the helpers that read it.
pub const File = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    pack_path: []const u8,
    name: []const u8,
    /// Parsed by `parseGlb`, so it has a GLB binary chunk.
    gltf: *const Gltf,
};

const glb_header_bytes = 12;
const glb_chunk_header_bytes = 8;
const glb_json_chunk: u32 = 0x4E4F534A;
const glb_binary_chunk: u32 = 0x004E4942;
/// The largest `byteStride` glTF 2.0 allows.
const max_byte_stride = 252;

/// Parses `bytes` as a GLB file with a binary chunk.
pub fn parseGlb(gltf: *Gltf, bytes: []align(4) const u8) !void {
    try checkGlbLayout(bytes);
    try checkNodeTree(gltf.arena.allocator(), bytes[glb_header_bytes + glb_chunk_header_bytes ..][0..glbWord(bytes, 12)]);
    try gltf.parse(bytes);
}

/// zgltf indexes node children unchecked and recurses through them, and the loader walks parent chains, so the
/// nodes must form a forest: every child index in range, no node with two parents, no cycle.
fn checkNodeTree(arena: std.mem.Allocator, json_text: []const u8) !void {
    const Nodes = struct { nodes: []const struct { children: []const u32 = &.{} } = &.{} };
    const parsed = std.json.parseFromSliceLeaky(Nodes, arena, json_text, .{ .ignore_unknown_fields = true }) catch return error.InvalidModel;
    const parents = try arena.alloc(?u32, parsed.nodes.len);
    @memset(parents, null);
    for (parsed.nodes, 0..) |node, index| for (node.children) |child| {
        if (child >= parents.len or parents[child] != null) return error.InvalidModel;
        parents[child] = @intCast(index);
    };
    // With one parent per node, a chain longer than the node count must repeat a node.
    for (parents) |first| {
        var parent = first;
        var steps: usize = 0;
        while (parent) |index| : (parent = parents[index]) {
            steps += 1;
            if (steps > parents.len) return error.InvalidModel;
        }
    }
}

/// zgltf panics on, or reads past, a GLB whose header and chunks disagree with its length, so the loader checks them
/// first: a version 2 header giving the file's length, then a JSON chunk and a binary chunk that ends the file.
fn checkGlbLayout(bytes: []const u8) !void {
    if (bytes.len < glb_header_bytes + 2 * glb_chunk_header_bytes or !std.mem.eql(u8, bytes[0..4], "glTF")) return error.NotGlb;
    if (glbWord(bytes, 4) != 2 or glbWord(bytes, 8) != bytes.len) return error.NotGlb;
    const json_length = glbWord(bytes, 12);
    // The binary chunk header must stay word-aligned, as zgltf reads it.
    if (glbWord(bytes, 16) != glb_json_chunk or json_length % 4 != 0) return error.NotGlb;
    const binary_header = glb_header_bytes + glb_chunk_header_bytes + @as(usize, json_length);
    if (binary_header > bytes.len - glb_chunk_header_bytes or glbWord(bytes, binary_header + 4) != glb_binary_chunk) return error.NotGlb;
    if (binary_header + glb_chunk_header_bytes + @as(usize, glbWord(bytes, binary_header)) != bytes.len) return error.NotGlb;
}

fn glbWord(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn accessor(file: File, index: usize) !Gltf.Accessor {
    if (index >= file.gltf.data.accessors.len) return error.InvalidModel;
    return file.gltf.data.accessors[index];
}

/// The bytes of element `element` of `source`, checked to lie in the GLB binary, which holds buffer 0.
fn elementBytes(file: File, source: Gltf.Accessor, element: usize) ![]const u8 {
    if (element >= source.count) return error.InvalidModel;
    const view_index = source.buffer_view orelse return error.InvalidModel;
    if (view_index >= file.gltf.data.buffer_views.len) return error.InvalidModel;
    const view = file.gltf.data.buffer_views[view_index];
    if (view.buffer != 0) return error.InvalidModel;
    const size = source.component_type.byteSize() * source.type.componentCount();
    const stride = view.byte_stride orelse size;
    if (stride > max_byte_stride) return error.InvalidModel;
    // The offsets and count come from the file, so the sums may overflow.
    const offset = std.math.add(usize, view.byte_offset, source.byte_offset) catch return error.InvalidModel;
    const skipped = std.math.mul(usize, element, stride) catch return error.InvalidModel;
    const start = std.math.add(usize, offset, skipped) catch return error.InvalidModel;
    const binary = file.gltf.glb_binary.?;
    if (size > binary.len or start > binary.len - size) return error.InvalidModel;
    return binary[start..][0..size];
}

/// Element `element` of an accessor with `n` components: floats as they are, integers normalized to [0, 1] or, when
/// signed, [-1, 1].
pub fn vectorElement(comptime n: usize, file: File, source: Gltf.Accessor, element: usize) ![n]f32 {
    if (source.type.componentCount() != n) return error.InvalidModel;
    const bytes = try elementBytes(file, source, element);
    var result: [n]f32 = undefined;
    for (&result, 0..) |*component, index| component.* = switch (source.component_type) {
        .float => @bitCast(std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little)),
        .unsigned_byte => @as(f32, @floatFromInt(bytes[index])) / 255,
        .unsigned_short => @as(f32, @floatFromInt(std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little))) / 65535,
        .byte => @max(@as(f32, @floatFromInt(@as(i8, @bitCast(bytes[index])))) / 127, -1),
        .short => @max(@as(f32, @floatFromInt(std.mem.readInt(i16, bytes[index * 2 ..][0..2], .little))) / 32767, -1),
        else => return error.InvalidModel,
    };
    return result;
}

/// Element `element` of an unsigned integer accessor with `n` components, as integers.
pub fn integerElement(comptime n: usize, file: File, source: Gltf.Accessor, element: usize) ![n]u32 {
    if (source.type.componentCount() != n) return error.InvalidModel;
    const bytes = try elementBytes(file, source, element);
    var result: [n]u32 = undefined;
    for (&result, 0..) |*component, index| component.* = switch (source.component_type) {
        .unsigned_byte => bytes[index],
        .unsigned_short => std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little),
        .unsigned_integer => std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little),
        else => return error.InvalidModel,
    };
    return result;
}

test {
    std.testing.refAllDecls(@This());
}

test "parseGlb rejects a file that is not GLB" {
    var gltf: Gltf = .init(std.testing.allocator);
    defer gltf.deinit();
    const obj_text align(4) = "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".*;
    try std.testing.expectError(error.NotGlb, parseGlb(&gltf, &obj_text));
}

test "checkNodeTree rejects out-of-range children, shared children, and cycles" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try checkNodeTree(allocator, "{\"nodes\":[{\"children\":[1]},{}]}");
    try std.testing.expectError(error.InvalidModel, checkNodeTree(allocator, "{\"nodes\":[{\"children\":[2]},{}]}"));
    try std.testing.expectError(error.InvalidModel, checkNodeTree(allocator, "{\"nodes\":[{\"children\":[1]},{\"children\":[1]}]}"));
    try std.testing.expectError(error.InvalidModel, checkNodeTree(allocator, "{\"nodes\":[{\"children\":[1]},{\"children\":[0]}]}"));
}

test "checkGlbLayout rejects a truncated GLB, a wrong version, and a missing binary chunk" {
    // A header, a four-byte JSON chunk, and an empty binary chunk.
    const words: [8]u32 = .{ 0x46546C67, 2, 32, 4, glb_json_chunk, std.mem.readInt(u32, "{}  ", .little), 0, glb_binary_chunk };
    const glb = std.mem.asBytes(&words);
    try checkGlbLayout(glb);
    try std.testing.expectError(error.NotGlb, checkGlbLayout(glb[0..28]));
    var wrong_version = words;
    wrong_version[1] = 1;
    try std.testing.expectError(error.NotGlb, checkGlbLayout(std.mem.asBytes(&wrong_version)));
    var no_binary = words;
    no_binary[7] = glb_json_chunk;
    try std.testing.expectError(error.NotGlb, checkGlbLayout(std.mem.asBytes(&no_binary)));
}
