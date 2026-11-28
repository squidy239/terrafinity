#ifndef MESHLET_GLSL
#define MESHLET_GLSL

// Scene data shared by the cull, task/mesh, and fragment shaders. Mirrors gpu.zig and meshlet.zig.

#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference2 : require
#extension GL_EXT_buffer_reference_uvec2 : require

const uint chunk_size = 32u;
// meshlet_max_faces must equal meshlet.max_faces.
const uint meshlet_max_faces = 16u, meshlet_header_words = 4u;
// Batches cover at most this many meshlets: one task workgroup each.
const uint batch_meshlets = 32u; // gpu.batch_meshlets

const uint phase_early = 0u, phase_late = 1u, phase_transparent = 2u;

const uint view_occlusion = 1u, view_shadow = 2u;

// A dynamic instance is a GPU-voxelized object (voxelize.comp): its meshlets live in `dynamic_faces`, it draws only
// in the main early pass, and it keeps no occlusion history, since its meshlets change every frame.
const uint instance_transparent = 1u, instance_dynamic = 2u;

const uint debug_meshlet_colors = 1u, debug_no_volume_scatter = 2u;

// Batch word 1: first meshlet (16 bits), count - 1 (5 bits), drawn-early flag.
const uint batch_count_shift = 16u;
const uint batch_drawn_early = 1u << 21u;

struct Instance {
    // xyz: block (0, 0, 0)'s center relative to the scene anchor, or to the eye when dynamic (instanceRelative).
    // w: block scale.
    vec4 origin_scale;
    // First word of the mesh in the face buffer.
    uint data_word;
    // 0 marks an inactive slot.
    uint meshlet_count;
    uint flags;
    // Exclusive meshlet end per direction, two u16 per word.
    uint direction_ends[3];
    uint pad0;
    uint pad1;
};

struct View {
    // Maps camera-relative positions to clip space.
    mat4 projview;
    // Camera-relative frustum planes: inside when dot(xyz, p) + w >= 0.
    vec4 planes[6];
    // xyz: whole blocks from the scene anchor to the camera (gpu.Eye), w: smallest chunk size that casts (shadow views).
    vec4 eye;
    vec2 pyramid_size;
    uint mip_count;
    uint flags;
    // Directions that can face the view at all (shadow views cull by light direction).
    uint direction_mask;
    uint visibility_bit;
    // List index per phase.
    uint lists[3];
    // The camera's offset past eye.xyz, below one block.
    float eye_fraction[3];
    // Camera-relative position per unit clip w, affine in the pixel coordinate (viewFragPos).
    // The w components are the x, y, z texture shifts (faceUv).
    vec4 ray_x;
    vec4 ray_y;
    vec4 ray_origin;
};

// The leading three words are the indirect mesh-task dispatch.
struct ListState {
    uint group_x;
    uint group_y;
    uint group_z;
    uint count;
    uint base;
    uint capacity;
    // Nonzero when list_finalize capped the dispatch and dropped batches.
    uint dropped;
    uint pad0;
};

struct Stats {
    uint frustum_culled;
    uint occluded_instances;
    uint occluded_meshlets;
    uint batch_overflow;
    uint main_meshlets[3];
    uint main_faces[3];
    uint shadow_meshlets;
    uint shadow_faces;
    uint pad0;
    uint pad1;
};

// Task to mesh: one surviving meshlet per mesh workgroup.
struct MeshletPayload {
    uint instance;
    uint meshlets[batch_meshlets];
};

// Mirrors BlockMaterials.BlockMaterial: one block's material, indexed by its texture.
struct Material {
    float density;
    float reflectance;
    float waves;
    float pad3;
    vec3 volume_color;
    float caustics;
    float refraction_index;
    float pad0, pad1, pad2;
};

layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer MaterialBuffer {
    Material items[];
};

// Mirrors gpu.max_wave_layers.
const uint max_wave_layers = 3u;

// Mirrors gpu.WaveLayer: one layer of scrolling gradient noise. The camera's whole block sits at lattice cell `cell`
// plus `offset`; the lattice has `frequency` cells per block, and the layer tilts the surface up to `strength`.
struct WaveLayer {
    ivec2 cell;
    vec2 offset;
    float frequency;
    float strength;
    uint pad0, pad1;
};

// Mirrors gpu.EyeMedium: the material of the medium the camera sits in, the material of the nearest open surface in
// the camera's column (each eye_material_none when there is none), and the height above the camera where that medium
// ends (negative when the camera is above it).
struct EyeMedium {
    uint material;
    uint surface_material;
    float height;
    uint pad0;
};

const uint eye_material_none = 0xFFFFFFFFu;

// Mirrors gpu.WaterParams: the camera's whole block along world x and z, the pattern clock in seconds, the wind's
// octave gain, warp reach in blocks, and warp drift phase, the wave layers, and the camera's medium.
struct WaterParams {
    ivec2 eye_block;
    float time;
    uint layer_count;
    float octave_gain;
    float warp_reach;
    float warp_phase;
    uint pad0;
    WaveLayer layers[max_wave_layers];
    EyeMedium eye;
};

layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer InstanceBuffer {
    Instance items[];
};

layout(buffer_reference, std430, buffer_reference_align = 4) buffer WordBuffer {
    uint words[];
};

layout(buffer_reference, std430, buffer_reference_align = 8) buffer BatchBuffer {
    uvec2 items[];
};

layout(buffer_reference, std430, buffer_reference_align = 16) buffer ListBuffer {
    ListState items[];
};

layout(buffer_reference, std430, buffer_reference_align = 16) buffer StatsBuffer {
    Stats stats;
};

layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer GlobalsBuffer {
    InstanceBuffer instances;
    WordBuffer instance_visibility;
    WordBuffer faces;
    BatchBuffer batches;
    ListBuffer lists;
    StatsBuffer stats;
    uint instance_count;
    // gpu.Globals.DebugFlags bits.
    uint debug_flags;
    // instance_visibility as it stood at frame start. Shadow late culls read it, since earlier tiles of a cascade rewrite the live bits.
    WordBuffer shadow_history;
    // Meshlets of the dynamic instances, which voxelize.comp rewrites every frame.
    WordBuffer dynamic_faces;
    // voxelize.comp's VoxelFrame: every voxel buffer and the frame's counts.
    WordBuffer voxel_frame;
    // The block materials (BlockMaterials.zig).
    MaterialBuffer materials;
    // This frame slot's sky params (sky.glsl `SkyParams`), as an address: shaders construct it into a local.
    uvec2 sky;
    WaterParams water;
    View views[];
};

layout(push_constant) uniform PushConstants {
    GlobalsBuffer globals;
    uint view;
    uint phase;
    // xyz: unit direction toward the sun, w: day factor.
    vec4 sun;
} pc;

// The face axes per direction: normal, u, v (meshlet.zig axes).
uvec3 directionAxes(uint direction) {
    uint normal = direction >> 1u;
    return normal == 0u ? uvec3(0u, 1u, 2u) : (normal == 1u ? uvec3(1u, 0u, 2u) : uvec3(2u, 0u, 1u));
}

// Even directions face the positive axis.
bool directionPositive(uint direction) {
    return (direction & 1u) == 0u;
}

// The inward shading normal of a face direction, opposite its outward axis.
vec3 directionInwardNormal(uint direction) {
    vec3 normal = vec3(0.0);
    normal[direction >> 1u] = directionPositive(direction) ? -1.0 : 1.0;
    return normal;
}

// The address of the word buffer holding an instance's meshlets. Callers construct the WordBuffer into a declared
// local: glslang leaves a ternary's buffer-reference temporary without the aliasing decoration spirv-val requires.
uvec2 instanceWordsAddress(Instance instance) {
    return (instance.flags & instance_dynamic) != 0u ? uvec2(pc.globals.dynamic_faces) : uvec2(pc.globals.faces);
}

// The instance's block (0, 0, 0) center relative to the camera's whole block (`gpu.Eye`), exact in f32. Static origins
// count from the anchor with `eye.xyz`, and voxelize.comp writes dynamic origins relative to the camera's whole block.
vec3 instanceWholeOffset(Instance instance, View view) {
    return (instance.flags & instance_dynamic) != 0u ? instance.origin_scale.xyz : instance.origin_scale.xyz - view.eye.xyz;
}

vec3 eyeFraction(View view) {
    return vec3(view.eye_fraction[0], view.eye_fraction[1], view.eye_fraction[2]);
}

// The instance's block (0, 0, 0) center relative to the camera. Positions that must agree across instances, such as
// face corners, add their exact offset to instanceWholeOffset before subtracting eyeFraction, so they round once.
vec3 instanceRelative(Instance instance, View view) {
    precise vec3 relative = instanceWholeOffset(instance, view) - eyeFraction(view);
    return relative;
}

// Voxels per block along an axis, as a power of two: 4 for 1/16-block voxels, 0 for blocks and coarser levels.
// Clamped to VoxelObject.max_voxel_shift, so a zero or tiny scale cannot overflow the uv scale.
uint scaleShift(float scale) {
    return scale < 1.0 ? uint(clamp(round(-log2(max(scale, 1.0 / 1024.0))), 0.0, 10.0)) : 0u;
}

// The mesh stage packs each face's material (low 16 bits), direction (3 bits), scale shift (4 bits), and debug
// meshlet hash (the top 9 bits, zero unless the meshlet color view is on) into one per-primitive word, since
// per-primitive and per-vertex outputs bound how many mesh and fragment warps can start.
uint packFaceInfo(uint material, uint direction, uint scale_shift, uint debug_hash) {
    return material | (direction << 16u) | (scale_shift << 19u) | (debug_hash << 23u);
}

// A colored face carries its RGB instead of a texture index: red and green in the material bits, bit 23 set, and
// blue in the top 8 bits. The meshlet color view reuses the top 9 bits for its hash, so a fragment stage that
// reads colored faces checks `meshletColorsOn` instead of testing the hash.
const uint face_colored_bit = 1u << 23u;

uint packColoredFaceInfo(uint rgba, uint direction, uint scale_shift) {
    return (rgba & 0xFFFFu) | (direction << 16u) | (scale_shift << 19u) | face_colored_bit | (((rgba >> 16u) & 0xFFu) << 24u);
}

bool faceColored(uint face_info) {
    return (face_info & face_colored_bit) != 0u;
}

// Raw, like the block textures, which load as unorm.
vec3 faceColor(uint face_info) {
    return vec3(face_info & 0xFFu, (face_info >> 8u) & 0xFFu, face_info >> 24u) / 255.0;
}

bool meshletColorsOn() {
    return (pc.globals.debug_flags & debug_meshlet_colors) != 0u;
}

// A nonzero 9-bit hash of one meshlet, so a fragment stage without colored faces can tell the color view is on.
uint meshletDebugHash(uint instance, uint meshlet) {
    uint x = instance * 0x9E3779B9u ^ meshlet * 0x85EBCA6Bu;
    x ^= x >> 16u;
    x *= 0x7FEB352Du;
    x ^= x >> 15u;
    return x % 511u + 1u;
}

uint faceDebugHash(uint face_info) {
    return face_info >> 23u;
}

// A saturated hue per hash, so neighboring meshlets rarely share a color.
vec3 meshletDebugColor(uint debug_hash) {
    float hue = fract(float(debug_hash) * 0.618034);
    vec3 rgb = clamp(abs(fract(hue + vec3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0, 0.0, 1.0);
    return mix(vec3(1.0), rgb, 0.8);
}

uint faceMaterial(uint face_info) {
    return face_info & 0xFFFFu;
}

uint faceDirection(uint face_info) {
    return (face_info >> 16u) & 7u;
}

uint faceScaleShift(uint face_info) {
    return (face_info >> 19u) & 15u;
}

// The camera-relative position under a fragment, rebuilt from its pixel and clip w so the mesh
// stage needs no position output. Pass gl_FragCoord.
vec3 viewFragPos(View view, vec4 frag_coord) {
    return (frag_coord.x * view.ray_x.xyz + frag_coord.y * view.ray_y.xyz + view.ray_origin.xyz) / frag_coord.w;
}

// Texture coordinates run in world blocks along the face's in-plane axes: corners sit on whole block coordinates and
// textures repeat per block, so the camera-relative position plus the view's per-axis shift (the ray w components,
// `textureShift`) is the uv. A voxel of 2^-shift blocks has its corners on the grid subdivided 2^shift times
// (VoxelObjects.place), so scaling the uv by 2^shift repeats the texture per voxel; the shift is fract(eye + 0.5), so
// scaling it moves it only by whole numbers and stays exact far from the origin.
vec2 faceUv(vec3 frag_pos, uint face_info, uint view_index) {
    uvec3 axes = directionAxes(faceDirection(face_info));
    vec3 shift = vec3(pc.globals.views[view_index].ray_x.w, pc.globals.views[view_index].ray_y.w, pc.globals.views[view_index].ray_origin.w);
    return vec2(frag_pos[axes.y] + shift[axes.y], frag_pos[axes.z] + shift[axes.z]) * float(1u << faceScaleShift(face_info));
}

uint directionEnd(Instance instance, uint direction) {
    return (instance.direction_ends[direction >> 1u] >> ((direction & 1u) << 4u)) & 0xFFFFu;
}

// Header info word: direction 0..2, face count-1 3..7, palette count-1 8..12, colored 13 (meshlet.Info).
struct HeaderInfo {
    uint direction;
    uint face_count;
    uint palette_count;
    // Each palette word is one RGBA8 color instead of two texture indices.
    bool colored;
};

const uint header_colored_bit = 1u << 13u;

// Mirrors meshlet.PaletteEntry: a block texture in bits 0..4, the coat flag in bit 5, then in sixteenths of a block how
// far a fluid face's top edge sits below its block's top (6..10) and its bottom edge above its block's bottom (11..15).
const uint palette_texture_mask = 31u;
// How far a riser's film of pouring water stands in front of the wall, in blocks.
const float coating_thickness = 0.125;

bool paletteCoat(uint entry) {
    return (entry & 32u) != 0u;
}

float paletteDrop(uint entry) {
    return float((entry >> 6u) & 31u) / 16.0;
}

float paletteRise(uint entry) {
    return float((entry >> 11u) & 31u) / 16.0;
}

HeaderInfo headerInfo(uint info) {
    return HeaderInfo(info & 7u, ((info >> 3u) & 31u) + 1u, ((info >> 8u) & 31u) + 1u, (info & header_colored_bit) != 0u);
}

void boundsRange(uint bounds, out uvec3 low, out uvec3 high) {
    low = (uvec3(bounds) >> uvec3(0u, 5u, 10u)) & 31u;
    high = (uvec3(bounds) >> uvec3(15u, 20u, 25u)) & 31u;
}

bool boxInFrustum(View view, vec3 box_min, vec3 box_max) {
    for (int i = 0; i < 6; i++) {
        vec4 plane = view.planes[i];
        if (dot(plane.xyz, mix(box_min, box_max, greaterThan(plane.xyz, vec3(0.0)))) + plane.w < 0.0) return false;
    }
    return true;
}

#endif
