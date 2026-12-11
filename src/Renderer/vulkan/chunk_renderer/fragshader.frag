#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"
#include "clouds.glsl"
#include "sky.glsl"

layout(early_fragment_tests) in;

// The grass pipeline (ChunkRenderer.createGrassPipeline) sets it: every grass face is colored, so no texture is read,
// and its face direction is the face the blade grows from, so a blade takes its ground's light and filtered shadow.
layout(constant_id = 0) const bool grass_faces = false;

layout(location = 0) out vec4 frag_color;

layout(location = 2) perprimitiveEXT flat in uint face_info;
layout(set = 0, binding = 0) uniform sampler2D textures[];

// How strongly face orientation affects brightness: 1.0 keeps the full directional term.
const float normal_effect = 0.5;

// The direct light `strength` from unit `to_light` (the sun or the moon) on camera-relative `frag_pos`, shadowed by the
// cascades when they serve that light and by the clouds. directionInwardNormal gives inward normals, so Lambert is
// dot(normal, -to_light).
float directLight(vec3 to_light, float strength, bool served, vec3 frag_pos, vec3 normal) {
    float ndl = max(dot(normal, -to_light), 0.0);
    float direct = mix(1.0, ndl, normal_effect) * strength;
    // An off light needs no taps, and the cascade debug view tints instead of shadowing.
    if (direct <= 0.0) return 0.0;
    if (served && shadow_params.debug_colors == 0u) direct *= sampleShadow(frag_pos, normal, ndl);
    return direct * cloudDirectLight(to_light, frag_pos, eyeFraction(pc.globals.views[pc.view]));
}

void main()
{
    vec3 frag_pos = viewFragPos(pc.globals.views[pc.view], gl_FragCoord);
    uint side = faceDirection(face_info);
    vec3 normal = directionInwardNormal(side);

    // The fetch runs for colored faces too, at texture 0, so its implicit derivatives stay in uniform control flow.
    bool colored = grass_faces || faceColored(face_info);
    vec4 texel = grass_faces ? vec4(1.0) : texture(textures[nonuniformEXT(colored ? 0u : faceMaterial(face_info))], faceUv(frag_pos, face_info, pc.view));
    frag_color = colored ? vec4(faceColor(face_info), 1.0) : texel;
    if (meshletColorsOn()) frag_color.rgb = meshletDebugColor(faceDebugHash(face_info));
    // Debug view: tint the final color by cascade so the split boundaries show.
    if (shadow_params.cascade_count != 0u && shadow_params.debug_colors != 0u) frag_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
    // The light in shadow, the same at every time of day, plus each direct term where a face meets its light. Clouds
    // and cast shadows dim only the direct terms: the open sky around them still lights the ground.
    SkyParams sky = SkyParams(pc.globals.sky);
    float light = sky.ambient + directLight(pc.sun.xyz, sky.sun_light, !moonShadows(sky), frag_pos, normal) +
        directLight(sky.moon_dir.xyz, sky.moon_light, moonShadows(sky), frag_pos, normal);
    frag_color = vec4(light * frag_color.rgb, frag_color.a);
}
