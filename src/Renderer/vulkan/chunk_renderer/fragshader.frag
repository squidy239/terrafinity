#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"

layout(early_fragment_tests) in;

layout(location = 0) out vec4 frag_color;

layout(location = 0) in vec3 frag_pos;
layout(location = 1) in vec2 in_uv;
layout(location = 2) perprimitiveEXT flat in uint block_array_layer;
layout(location = 3) perprimitiveEXT flat in uint side;
layout(set = 0, binding = 0) uniform sampler2D textures[];

const vec3 face_normals[6] = vec3[](
    vec3(-1.0,  0.0,  0.0),
    vec3( 1.0,  0.0,  0.0),
    vec3( 0.0, -1.0,  0.0),
    vec3( 0.0,  1.0,  0.0),
    vec3( 0.0,  0.0, -1.0),
    vec3( 0.0,  0.0,  1.0)
);

// How strongly face orientation affects brightness. 1.0 keeps the full directional
// term; lower values pull it toward a constant, so lit and unlit faces differ less.
const float normal_effect = 0.5;
// Ambient (sky) term endpoints mixed by sun_day: the floor brightness at night vs noon.
// The 0.2 night floor runs darker than the transparent/scatter 0.3 floor; separate
// quantity, so each stays per-file.
const float ambient_min = 0.2;
const float ambient_max = 0.5;

void main()
{
    vec3 normal = face_normals[side];
    vec3 sun_dir_norm = pc.sun.xyz;
    float sun_day = pc.sun.w;

    frag_color = texture(textures[nonuniformEXT(block_array_layer)], in_uv);
    // face_normals are the inward (geometric) cube-face normals, so Lambert is
    // dot(normal, -sun_dir): light travels away from the sun along -sun_dir.
    float ndl = max(dot(normal, -sun_dir_norm), 0.0);
    float directional = mix(1.0, ndl, normal_effect);
    float light = mix(ambient_min, ambient_max, sun_day) + directional * sun_day;

    if (shadow_params.cascade_count != 0u) {
        if (shadow_params.debug_colors != 0u) {
            // Debug view: tint the final color by cascade so the split boundaries show.
            frag_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
        } else {
            float shadow = sampleShadow(frag_pos, normal, ndl);
            // The ambient (sky) term stays unshadowed so shadowed areas keep a natural
            // floor instead of crushing to black; only the direct sun term darkens.
            light = mix(ambient_min, ambient_max, sun_day) + directional * sun_day * shadow;
        }
    }
    frag_color = vec4(light * frag_color.rgb, frag_color.a);
}
