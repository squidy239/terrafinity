#ifndef MESHLET_GLSL
#define MESHLET_GLSL

// Scene data shared by the cull, task/mesh, and fragment shaders. Mirrors gpu.zig and meshlet.zig.

#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference2 : require

const uint chunk_size = 32u;
const uint meshlet_max_faces = 32u, meshlet_header_words = 4u;
// Batches cover at most this many meshlets: one task workgroup each.
const uint batch_meshlets = 32u;

const uint phase_early = 0u, phase_late = 1u, phase_transparent = 2u;

const uint view_occlusion = 1u, view_shadow = 2u;

const uint instance_transparent = 1u;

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
    // Shadow views: the tile's bit index in shadow_early_tiles.
    uint shadow_slot;
    uint pad1;
    uint pad2;
};

// The leading three words are the indirect mesh-task dispatch.
struct ListState {
    uint group_x;
    uint group_y;
    uint group_z;
    uint count;
    uint base;
    uint capacity;
    uint pad0;
    uint pad1;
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
    // One word per instance slot, cleared each frame: bit shadow_slot marks that the tile's early pass emitted it.
    WordBuffer shadow_early_tiles;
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
