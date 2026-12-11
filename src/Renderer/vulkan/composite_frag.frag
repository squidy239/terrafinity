#version 460 core

#include "chunk_renderer/water.glsl"
#include "shadow.glsl"

// Composes the opaque scene, the WBOIT surfaces, and the volumes into the swapchain image. It shares the chunk
// pipeline layout, so it reads the frame's globals and the pushed frame set.

layout(location = 0) out vec4 out_color;

layout(set = 1, binding = 0) uniform sampler2D opaque_depth_texture;
layout(set = 1, binding = 4) uniform sampler2D scene_color_texture;
layout(set = 1, binding = 5) uniform sampler2D oit_accum;
layout(set = 1, binding = 6) uniform sampler2D oit_reveal;
layout(set = 1, binding = 7) uniform sampler2D oit_volume_weight;

void main() {
    ivec2 texel_coord = ivec2(gl_FragCoord.xy);
    vec4 accum = texelFetch(oit_accum, texel_coord, 0);
    vec3 opaque_color = texelFetch(scene_color_texture, texel_coord, 0).rgb;
    vec3 optical_depth = accum.rgb;
    vec2 volume = texelFetch(oit_volume_weight, texel_coord, 0).rg;
    float volume_depth = volume.x;
    float light_depth = volume.y;

    // The camera-relative point one unit of view depth along this pixel's ray.
    vec3 ray = viewFragPos(pc.globals.views[pc.view], vec4(gl_FragCoord.xy, 0.0, 1.0));
    float slant = length(ray);
    float raw = texelFetch(opaque_depth_texture, texel_coord, 0).r;
    vec3 scatter_light = volumeScatterLight();
    vec3 bed = opaquePoint(ray, raw);
    EyeMedium camera_medium = cameraMedium();
    float surface_y = camera_medium.height;
    if (eyeInMedium()) {
        // The camera sits inside a volume, so its rays start without an entry face: the camera is one, at view depth 0,
        // and a top one when the medium has an open surface, so a bed below it takes the depth the sunlight lighting it
        // crossed. Each exit face then cancels all but the part of the ray inside the volume.
        Material mat = eyeMedium();
        float medium_depth = faceOpticalDepth(mat, raw, 0.0, slant, true, eyeSurfaceOpen(), bed, surface_y);
        optical_depth += medium_depth * mediumAbsorption(mat);
        volume_depth += medium_depth;
        light_depth += medium_depth * volumeLight(camera_medium.material, vec3(0.0));
        scatter_light = eyeMediumLight(ray / slant);
        // Caustics on that bed, as the transparent pass gives a bed seen from above.
        if (raw > 0.0 && eyeSurfaceOpen() && causticsReach(mat, bed, surface_y)) {
            opaque_color *= max(1.0 + sampleShadow(bed, directionInwardNormal(up_direction), pc.sun.y) * causticLight(bed, surface_y, mat), 0.0);
        }
    }
    // A camera within about a centimeter of the column's open surface sees part of it closer than the near plane,
    // which clips it out of those pixels. The composite writes what that face would have, so the view stays smooth
    // as the camera crosses the surface instead of the camera having to keep away from it.
    float surface_depth = surface_y / ray.y;
    if (eyeSurfaceOpen() && surface_depth > 0.0 && surface_depth < near_plane) {
        Material surface = pc.globals.materials.items[camera_medium.surface_material];
        float face_depth = faceOpticalDepth(surface, raw, surface_depth, slant, surface_y < 0.0, true, bed, surface_y);
        optical_depth += face_depth * mediumAbsorption(surface);
        volume_depth += face_depth;
        light_depth += face_depth * volumeLight(camera_medium.surface_material, ray * surface_depth);
    }

    vec3 transmission = exp(-max(optical_depth, 0.0));
    vec3 background = opaque_color * transmission;

    // Stacked saturated faces can overflow the f16 volume sum to Inf, so Inf/Inf -> NaN.
    if (volumesScatter() && volume_depth > 0.0 && volume_depth < 65504.0) {
        vec3 avg_volume_color = clamp(1.0 - optical_depth / volume_depth, 0.01, 1.0);
        // The second volume channel integrates each face's local light over the same signed view segments.
        background += avg_volume_color * scatter_light * (1.0 - transmission) * clamp(light_depth / volume_depth, 0.0, 1.0);
    }

    float revealage = accum.a;
    if (revealage < 1.0) {
        vec4 wboit_accum = texelFetch(oit_reveal, texel_coord, 0);
        vec3 surface_color = wboit_accum.rgb / max(wboit_accum.a, 1e-10);
        out_color = vec4(surface_color * (1.0 - revealage) + background * revealage, 1.0);
    } else {
        out_color = vec4(background, 1.0);
    }
}
