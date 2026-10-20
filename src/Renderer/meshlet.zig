//! Packed meshlet format shared by the CPU mesher and meshlet.glsl: one flat u32 word
//! stream, all headers (sorted by direction) then each meshlet's palette and faces.

const std = @import("std");

const Chunk = @import("../world/Chunk.zig");

pub const Direction = Chunk.Encoding.FaceRotation;
pub const direction_count = std.enums.values(Direction).len;

/// Faces per meshlet. A mesh workgroup emits four vertices and two triangles per face.
pub const max_faces = 32;
/// Words per header.
pub const header_words = @sizeOf(Header) / @sizeOf(u32);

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

/// Packed meshlet header word: direction, face count - 1, and palette count - 1.
pub const Info = packed struct(u32) {
    direction: Direction,
    face_count_minus_one: u5,
    palette_count_minus_one: u5,
    _: u19 = 0,
};

pub const Header = extern struct {
    /// First palette word, relative to the mesh start. The faces follow the palette, two u16 per word.
    data_word: u32,
    bounds: Bounds,
    info: Info,
    /// GPU-written visibility bits: bit 0 is the main view, bit 1 + c is shadow cascade c. A set bit passed that view's last occlusion test.
    visibility: u32 = 0,
};

comptime {
    if (@sizeOf(Header) != 16) @compileError("Header must stay 16 bytes to match meshlet.glsl");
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
    /// Exclusive header end per direction: direction d spans `direction_ends[d - 1] .. direction_ends[d]`.
    direction_ends: [direction_count]u16 = @splat(0),

    pub fn deinit(self: *Mesh, allocator: std.mem.Allocator) void {
        self.words.deinit(allocator);
    }

    pub fn meshletCount(self: *const Mesh) u32 {
        return self.direction_ends[direction_count - 1];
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

/// Upper bound on one mesh's words: every face of every block, split into the most meshlets possible with a full palette.
pub const max_mesh_words = blk: {
    const max_mesh_faces = Chunk.ChunkSize * Chunk.ChunkSize * Chunk.ChunkSize * direction_count;
    const max_meshlets = max_mesh_faces / max_faces + direction_count;
    break :blk max_mesh_faces + max_meshlets * (header_words + paletteWords(max_faces));
};

test {
    std.testing.refAllDecls(@This());
}
