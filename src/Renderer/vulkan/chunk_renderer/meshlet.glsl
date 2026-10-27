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

// Batch word 1: first meshlet (16 bits), count - 1 (5 bits), drawn-early flag.
const uint batch_count_shift = 16u;
const uint batch_drawn_early = 1u << 21u;

struct Instance {
    // xyz: absolute chunk origin in blocks, w: block scale.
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
    // xyz: absolute camera position, w: smallest chunk size that casts (shadow views).
    vec4 eye;
    vec2 pyramid_size;
    uint mip_count;
    uint flags;
    // Directions that can face the view at all (shadow views cull by light direction).
    uint direction_mask;
    uint visibility_bit;
    // List index per phase.
    uint lists[3];
    uint pad0;
    uint pad1;
    uint pad2;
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
    uint pad0;
    // instance_visibility as it stood at frame start. Shadow late culls read it, since earlier tiles of a cascade rewrite the live bits.
    WordBuffer shadow_history;
    // Meshlets of the dynamic instances, which voxelize.comp rewrites every frame.
    WordBuffer dynamic_faces;
    // voxelize.comp inputs: per-object parameters, model vertices and triangles, and a per-voxel material scratch.
    WordBuffer voxel_objects;
    WordBuffer voxel_vertices;
    WordBuffer voxel_triangles;
    WordBuffer voxel_materials;
    // Every object's material texture indices, and every object's per-material face counters.
    WordBuffer voxel_palette;
    WordBuffer voxel_counters;
    uint pad1;
    uint pad2;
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

// Voxels per block along an axis, as a power of two: 4 for 1/16-block voxels, 0 for blocks and coarser levels.
// Clamped to the 3 bits packFaceInfo keeps, so a zero or tiny scale cannot spill into the other fields.
uint scaleShift(float scale) {
    return scale < 1.0 ? uint(clamp(round(-log2(max(scale, 1.0 / 128.0))), 0.0, 7.0)) : 0u;
}

// The mesh stage packs each face's material (low 16 bits), direction (3 bits), and scale shift (3 bits) into one
// per-primitive word, since per-primitive and per-vertex outputs bound how many mesh and fragment warps can launch.
uint packFaceInfo(uint material, uint direction, uint scale_shift) {
    return material | (direction << 16u) | (scale_shift << 19u);
}

uint faceMaterial(uint face_info) {
    return face_info & 0xFFFFu;
}

uint faceDirection(uint face_info) {
    return (face_info >> 16u) & 7u;
}

uint faceScaleShift(uint face_info) {
    return face_info >> 19u;
}

// The camera-relative position under a fragment, rebuilt from its pixel and clip w so the mesh
// stage needs no position output. Pass gl_FragCoord.
vec3 viewFragPos(View view, vec4 frag_coord) {
    return (frag_coord.x * view.ray_x.xyz + frag_coord.y * view.ray_y.xyz + view.ray_origin.xyz) / frag_coord.w;
}

// Texture coordinates run in world blocks along the face's in-plane axes. Face corners sit on whole
// block coordinates and textures repeat per block, so the camera-relative position plus the view's
// per-axis shift (the ray w components, `textureShift`) is the uv; faces output none.
// A voxel of 2^-shift blocks has its corners on the block grid subdivided 2^shift times (VoxelObjects.gridOrigin),
// so scaling the uv by 2^shift repeats the texture per voxel. The shift is fract(eye + 0.5), so the scaled shift
// differs from fract((eye + 0.5) * 2^shift) by a whole number and stays exact far from the origin.
vec2 faceUv(vec3 frag_pos, uint face_info, uint view_index) {
    uvec3 axes = directionAxes(faceDirection(face_info));
    vec3 shift = vec3(pc.globals.views[view_index].ray_x.w, pc.globals.views[view_index].ray_y.w, pc.globals.views[view_index].ray_origin.w);
    return vec2(frag_pos[axes.y] + shift[axes.y], frag_pos[axes.z] + shift[axes.z]) * float(1u << faceScaleShift(face_info));
}

uint directionEnd(Instance instance, uint direction) {
    return (instance.direction_ends[direction >> 1u] >> ((direction & 1u) << 4u)) & 0xFFFFu;
}

// Header info word: direction 0..2, face count-1 3..7, palette count-1 8..12.
struct HeaderInfo {
    uint direction;
    uint face_count;
    uint palette_count;
};

HeaderInfo headerInfo(uint info) {
    return HeaderInfo(info & 7u, ((info >> 3u) & 31u) + 1u, ((info >> 8u) & 31u) + 1u);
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
