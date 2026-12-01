//! Packed meshlet format shared by the CPU mesher and meshlet.glsl: one flat u32 word
//! stream, all headers (sorted by group) then each meshlet's palette and faces.

const std = @import("std");

const Chunk = @import("../world/Chunk.zig");

pub const Direction = Chunk.Encoding.FaceRotation;
pub const direction_count = std.enums.values(Direction).len;
/// Header groups: one per face direction, then the grass group. A grass meshlet's faces are grass cells, one per open
/// face a grass block grows grass from (grass.task and grass.mesh), and no chunk pass draws them as faces. Every cell
/// is a 1x1 +y face at its block (u x, v z, layer y), whatever face it grows from, since meshlet bounds read the
/// extents; its palette entry is a `GrassEntry`.
pub const grass_group = direction_count;
pub const group_count = direction_count + 1;

/// A grass cell's palette entry: its block texture (where `PaletteEntry` keeps it), the face the blades grow out of,
/// and the fluid level in sixteenths of the block that face opens onto, or 0 under air. Mirrors grass.mesh.
pub const GrassEntry = packed struct(u16) {
    texture: u5,
    direction: Direction,
    water_level: u5 = 0,
    _: u3 = 0,

    comptime {
        if (@bitOffsetOf(GrassEntry, "texture") != @bitOffsetOf(PaletteEntry, "texture") or @bitOffsetOf(GrassEntry, "direction") != 5 or @bitOffsetOf(GrassEntry, "water_level") != 8)
            @compileError("GrassEntry layout must match grass.mesh");
    }
};

/// Faces per meshlet. A mesh workgroup emits four vertices and two triangles per face. The GPU reserves
/// output space for a full meshlet per workgroup, so 16 (64 vertices) launches about twice the warps of 32.
pub const max_faces = 16;
/// Vertices a full meshlet emits, which bounds the useful mesh workgroup size.
pub const max_vertices = 4 * max_faces;
/// Words per header.
pub const header_words = @sizeOf(Header) / @sizeOf(u32);
/// One chunk palette entry: a block texture plus, for a fluid face, how far its top edge sits below its block's top and
/// its bottom edge above its block's bottom, in sixteenths of a block. A `coat` face is the film of water pouring down
/// a riser: chunk.mesh moves it from the far side of its block to just in front of the wall it faces away from.
/// Mirrors the palette decoding in meshlet.glsl.
pub const PaletteEntry = packed struct(u16) {
    texture: u5,
    coat: bool = false,
    drop: u5 = 0,
    rise: u5 = 0,

    comptime {
        if (std.enums.values(@import("../world/Block.zig").Block).len > 1 << @bitSizeOf(@FieldType(PaletteEntry, "texture")))
            @compileError("block textures overflow the palette entry");
    }
};

/// One greedy quad: `u`/`v` run along the direction's in-plane axes (`Axes`), `layer` along its normal, `palette_index` selects the material.
pub const Face = packed struct(u32) {
    u: u5,
    v: u5,
    layer: u5,
    u_extent_minus_one: u5,
    v_extent_minus_one: u5,
    palette_index: u5,
    _: u2 = 0,
};

/// Inclusive chunk-local block bounds of a meshlet's faces.
pub const Bounds = packed struct(u32) {
    min_x: u5,
    min_y: u5,
    min_z: u5,
    max_x: u5,
    max_y: u5,
    max_z: u5,
    _: u2 = 0,
};

/// Packed meshlet header word: direction, face count - 1, palette count - 1, and the colored flag.
pub const Info = packed struct(u32) {
    direction: Direction,
    face_count_minus_one: u5,
    palette_count_minus_one: u5,
    /// Each pair of palette entries is one RGBA8 color instead of two texture indices. Only voxelized objects set it.
    colored: bool = false,
    _: u18 = 0,
};

pub const Header = extern struct {
    /// Word index of the first palette word in the mesh. The faces follow the palette, two u16 per word.
    data_word: u32,
    bounds: Bounds,
    info: Info,
    /// GPU-written visibility bits: bit 0 is the main view, bit 1 + c is shadow cascade c. A set bit passed that view's last occlusion test.
    visibility: u32 = 0,
};

comptime {
    if (@sizeOf(Header) != 16) @compileError("Header must stay 16 bytes to match meshlet.glsl");
}

// meshlet.glsl (`headerInfo`, `boundsRange`, `directionAxes`) and chunk.mesh decode these fields with literal shifts.
comptime {
    for ([_][]const u8{ "u", "v", "layer", "u_extent_minus_one", "v_extent_minus_one", "palette_index" }, 0..) |name, i| {
        if (@bitOffsetOf(Face, name) != i * 5 or @bitSizeOf(@FieldType(Face, name)) != 5) @compileError("Face layout must match chunk.mesh");
    }
    for ([_][]const u8{ "min_x", "min_y", "min_z", "max_x", "max_y", "max_z" }, 0..) |name, i| {
        if (@bitOffsetOf(Bounds, name) != i * 5 or @bitSizeOf(@FieldType(Bounds, name)) != 5) @compileError("Bounds layout must match boundsRange");
    }
    if (@bitOffsetOf(Info, "direction") != 0 or @bitSizeOf(Direction) != 3 or
        @bitOffsetOf(Info, "face_count_minus_one") != 3 or @bitOffsetOf(Info, "palette_count_minus_one") != 8)
        @compileError("Info layout must match headerInfo");
    if (max_faces > 32 or max_faces % 2 != 0) @compileError("face and palette counts are 5-bit minus-one fields in the shaders, and the palette packs two per word");
    // Direction / 2 is the axis and even directions face the positive axis.
    for (std.enums.values(Direction), 0..) |direction, i| {
        if (@backingInt(direction) != i) @compileError("Direction values must match directionAxes");
    }
}

/// Which chunk axis each face coordinate runs along, as indices into xyz.
pub const Axes = struct { normal: u2, u: u2, v: u2 };

pub fn axes(direction: Direction) Axes {
    return switch (direction) {
        .xplus, .xminus => .{ .normal = 0, .u = 1, .v = 2 },
        .yplus, .yminus => .{ .normal = 1, .u = 0, .v = 2 },
        .zplus, .zminus => .{ .normal = 2, .u = 0, .v = 1 },
    };
}

/// Words a palette of `count` entries occupies.
pub fn paletteWords(count: usize) usize {
    return (count + 1) / 2;
}

/// One packed mesh ready for upload.
pub const Mesh = struct {
    words: std.ArrayList(u32) = .empty,
    /// Exclusive header end per group: group g spans `group_ends[g - 1] .. group_ends[g]`.
    group_ends: [group_count]u16 = @splat(0),

    pub fn deinit(self: *Mesh, allocator: std.mem.Allocator) void {
        self.words.deinit(allocator);
    }

    pub fn meshletCount(self: *const Mesh) u32 {
        return self.group_ends[group_count - 1];
    }

    pub fn byteCount(self: *const Mesh) usize {
        return self.words.items.len * @sizeOf(u32);
    }

    pub fn header(self: *const Mesh, index: usize) Header {
        return std.mem.bytesAsValue(Header, std.mem.sliceAsBytes(self.words.items[index * header_words ..][0..header_words])).*;
    }

    pub fn faces(self: *const Mesh, h: Header) []const Face {
        const start = h.data_word + paletteWords(@as(usize, h.info.palette_count_minus_one) + 1);
        return std.mem.bytesAsSlice(Face, std.mem.sliceAsBytes(self.words.items[start..][0 .. @as(usize, h.info.face_count_minus_one) + 1]));
    }

    pub fn paletteEntry(self: *const Mesh, h: Header, index: usize) u16 {
        const word = self.words.items[h.data_word + index / 2];
        return @truncate(word >> @intCast(16 * (index % 2)));
    }
};

/// Upper bound on one mesh's words: every face of every block, split into the most meshlets possible with a full
/// palette. Grass cells fit within it: they sit only in the opaque mesh, at most one per exposed face, and opaque faces
/// each need a transparent neighbor, so at most about 3 faces plus 2.5 grass cells per block of the chunk.
pub const max_mesh_words = blk: {
    const max_mesh_faces = Chunk.ChunkSize * Chunk.ChunkSize * Chunk.ChunkSize * direction_count;
    const max_meshlets = max_mesh_faces / max_faces + group_count;
    break :blk max_mesh_faces + max_meshlets * (header_words + paletteWords(max_faces));
};

test {
    std.testing.refAllDecls(@This());
}

test "Info keeps the colored flag at bit 13, where meshlet.glsl reads it" {
    const info: Info = .{ .direction = .xplus, .face_count_minus_one = 0, .palette_count_minus_one = 0, .colored = true };
    try std.testing.expectEqual(@as(u32, 1 << 13), @as(u32, @bitCast(info)));
}
