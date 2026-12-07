#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"
#include "clouds.glsl"

layout(early_fragment_tests) in;

// The grass pipeline (ChunkRenderer.createGrassPipeline) sets it: every grass face is colored, so no texture is read,
// and its blades take one shadow tap, since they are too small for a soft penumbra to show.
layout(constant_id = 0) const bool grass_faces = false;

layout(location = 0) out vec4 frag_color;

layout(location = 2) perprimitiveEXT flat in uint face_info;
layout(set = 0, binding = 0) uniform sampler2D textures[];

// How strongly face orientation affects brightness: 1.0 keeps the full directional term.
const float normal_effect = 0.5;
// Ambient (sky) endpoints mixed by sun_day: the floor brightness at night vs noon. The 0.2 night floor stays in this file.
const float ambient_min = 0.2;
const float ambient_max = 0.5;

void main()
{
    vec3 frag_pos = viewFragPos(pc.globals.views[pc.view], gl_FragCoord);
    uint side = faceDirection(face_info);
    vec3 normal = directionInwardNormal(side);
    float sun_day = pc.sun.w;

    // The fetch runs for colored faces too, at texture 0, so its implicit derivatives stay in uniform control flow.
    bool colored = grass_faces || faceColored(face_info);
    vec4 texel = grass_faces ? vec4(1.0) : texture(textures[nonuniformEXT(colored ? 0u : faceMaterial(face_info))], faceUv(frag_pos, face_info, pc.view));
    frag_color = colored ? vec4(faceColor(face_info), 1.0) : texel;
    if (meshletColorsOn()) frag_color.rgb = meshletDebugColor(faceDebugHash(face_info));
    // directionInwardNormal gives inward normals, so Lambert is dot(normal, -sun_dir).
    float ndl = max(dot(normal, -pc.sun.xyz), 0.0);
    float ambient = mix(ambient_min, ambient_max, sun_day);
    float direct = mix(1.0, ndl, normal_effect) * sun_day;

    if (shadow_params.cascade_count != 0u) {
        if (shadow_params.debug_colors != 0u) {
            // Debug view: tint the final color by cascade so the split boundaries show.
            frag_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
        } else if (direct > 0.0) {
            // direct is 0 at night, where no shadow tile is valid, so it needs no taps.
            float shadow = sampleShadow(frag_pos, normal, ndl, !grass_faces);
            direct *= shadow;
            // A cast shadow also takes the daylight's share of the sky light, so shadow opacity 1 is black. A face
            // turned from the sun keeps it: the map cannot tell that face's own block from a caster.
            if (ndl > 0.0) ambient *= mix(1.0, shadow, sun_day);
        }
    }
    // A cloud's shadow dims only the sun: the open sky around the cloud still lights the ground.
    if (direct > 0.0) direct *= cloudSunlight(frag_pos, eyeFraction(pc.globals.views[pc.view]));
    frag_color = vec4((ambient + direct) * frag_color.rgb, frag_color.a);
}
