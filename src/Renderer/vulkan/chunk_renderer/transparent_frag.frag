#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"

// The pass depth-tests against the opaque depth with no depth write and never discards,
// so the early test only skips the body for fragments opaque geometry already hides.
// The volume's exit faces are dropped by that same test either way.
layout(early_fragment_tests) in;

layout(location = 0) out vec4 out_accum;
layout(location = 1) out vec4 out_reveal;
layout(location = 2) out float out_volume;

layout(location = 2) perprimitiveEXT flat in uint face_info;
layout(set = 0, binding = 0) uniform sampler2D textures[];
layout(set = 2, binding = 0) uniform sampler2D opaque_depth_texture;

struct MaterialGpu {
    float density;
    float fresnel_power;
    float min_opacity;
    vec3 volume_color;
};

layout(set = 1, binding = 0, std430) readonly buffer Materials {
    MaterialGpu materials[];
};

// WBOIT bounds: max_weight scales the z^3 falloff, min_weight floors far fragments above zero.
const float max_weight = 3000.0;
const float min_weight = 1e-2;
// Clamps the volume integral to f16 range so sky-referenced pairs cancel cleanly.
const float max_optical_depth = 64000.0;
// Must match core.zig's projection near (0.01), assumed by the reverse-Z near/depth linearization.
const float near_plane = 0.01;
// Minimum per-channel absorption so near-white volumes still extinguish slightly.
const float absorption_floor = 0.01;
// Surface ambient endpoints mixed by sun_day; the 0.3 night floor matches scatter_ambient in OitCompositor.zig.
const float ambient_min = 0.3;
const float ambient_max = 0.5;
// Sky pixels hold cleared depth 0.0 (infinite linearized); an entry/exit pair shares this reference.
const float sky_dist = 256.0;
// Clamp sky-referenced distances symmetrically so distant pairs cancel to zero; real backgrounds integrate their true distance.
const float sky_dist_max = 2048.0;

void main() {
    vec3 frag_pos = viewFragPos(pc.globals.views[pc.view], gl_FragCoord);
    uint block_array_layer = faceMaterial(face_info);
    uint side = faceDirection(face_info);
    // The texture fetch stays uniform: its implicit derivatives drive mip selection.
    vec4 unlit_color = texture(textures[nonuniformEXT(block_array_layer)], faceUv(frag_pos, face_info, pc.view));
    uint debug_hash = faceDebugHash(face_info);
    if (debug_hash != 0u) unlit_color.rgb = meshletDebugColor(debug_hash);

    float fragment_depth = 1.0 / gl_FragCoord.w;
    float bg_depth_raw = texelFetch(opaque_depth_texture, ivec2(gl_FragCoord.xy), 0).r;
    float bg_depth_linear_raw = near_plane / bg_depth_raw;
    bool bg_is_sky = bg_depth_raw == 0.0;
    float bg_depth_linear = bg_is_sky ? sky_dist : bg_depth_linear_raw;

    // Eye-Z depths scaled by the ray slant; 1 / fragment_depth is the already-bound gl_FragCoord.w.
    float frag_len = length(frag_pos);
    float slant = frag_len * gl_FragCoord.w;
    float dist_to_bg = (bg_depth_linear - fragment_depth) * slant;
    if (bg_is_sky) dist_to_bg = clamp(dist_to_bg, -sky_dist_max, sky_dist_max);
    // +1 on entry (front) faces, -1 on exit (back) faces.
    float face_sign = gl_FrontFacing ? 1.0 : -1.0;

    MaterialGpu mat = materials[nonuniformEXT(block_array_layer)];
    // Absorption is position-independent so entry/exit cancel; the composite applies day/night to scatter.
    vec3 absorption = max(vec3(1.0) - mat.volume_color, vec3(absorption_floor));
    float optical_depth = clamp(dist_to_bg * mat.density * face_sign, -max_optical_depth, max_optical_depth);
    vec3 channel_optical_depth = optical_depth * absorption;

    float surface_revealage = 0.0;
    vec4 surface_accum = vec4(0.0);

    // The unclamped reference keeps the surface term past sky_dist; the clamp serves only the volume integral.
    if (bg_depth_linear_raw >= fragment_depth && gl_FrontFacing) {
        // directionInwardNormal gives inward normals (see fragshader.frag), so Lambert uses -sun_dir.
        vec3 normal = directionInwardNormal(side);
        float sun_day = pc.sun.w;
        float ndl = max(dot(normal, -pc.sun.xyz), 0.0);
        float ambient = mix(ambient_min, ambient_max, sun_day);
        float direct = ndl * sun_day;
        if (shadow_params.cascade_count != 0u) {
            // Shadowing applies to the surface term only; the volume absorption stays position-independent.
            if (shadow_params.debug_colors != 0u) {
                unlit_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
            } else if (direct > 0.0) {
                // direct is 0 at night or on an unlit face, so the shadow needs no taps.
                direct *= sampleShadow(frag_pos, normal, ndl);
            }
        }
        vec4 color = vec4((ambient + direct) * unlit_color.rgb, unlit_color.a);

        // |dot(normal, -normalize(frag_pos))| without the second normalize; frag_len is the slant divisor.
        float n_dot_v = abs(dot(normal, frag_pos)) / frag_len;
        float fresnel = pow(1.0 - n_dot_v, mat.fresnel_power);
        float view_alpha = mix(color.a * mat.min_opacity, color.a, fresnel);

        float weight = view_alpha * max(min_weight, max_weight * gl_FragCoord.z * gl_FragCoord.z * gl_FragCoord.z);
        surface_accum = vec4(color.rgb * view_alpha, view_alpha) * weight;
        surface_revealage = view_alpha;
    }

    out_accum = vec4(channel_optical_depth, surface_revealage);
    out_reveal = surface_accum;
    out_volume = optical_depth;
}
