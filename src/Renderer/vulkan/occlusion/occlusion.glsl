#ifndef OCCLUSION_GLSL
#define OCCLUSION_GLSL

// Hi-Z occlusion test shared by the culling shaders. Include after meshlet.glsl; the
// depth pyramid is binding 3 of the pushed frame set (set 2). Main views use
// reversed-Z with a MIN-reduced pyramid; shadow views use standard depth with a
// MAX-reduced pyramid of the tile being rendered.

layout(set = 2, binding = 3) uniform sampler2D hiz_pyramid;

// True when the camera-relative box is provably hidden behind the pyramid: its nearest
// depth lies beyond every occluder covering its footprint. Conservative, so any doubt
// (near-plane crossing, offscreen corners) returns false (visible).
bool hizOccluded(View view, vec3 box_min, vec3 box_max) {
    bool reversed = (view.flags & view_shadow) == 0u;
    vec2 uv_min = vec2(1.0);
    vec2 uv_max = vec2(0.0);
    float nearest_depth = reversed ? 0.0 : 1.0;
    for (int i = 0; i < 8; i++) {
        vec3 corner = mix(box_min, box_max, vec3(i & 1, (i >> 1) & 1, (i >> 2) & 1));
        vec4 clip = view.projview * vec4(corner, 1.0);
        // A corner at or behind the eye plane makes the projected bounds unusable.
        if (clip.w <= 0.0) return false;
        vec3 ndc = clip.xyz / clip.w;
        vec2 uv = ndc.xy * 0.5 + 0.5;
        uv_min = min(uv_min, uv);
        uv_max = max(uv_max, uv);
        nearest_depth = reversed ? max(nearest_depth, ndc.z) : min(nearest_depth, ndc.z);
    }
    // Closer than the near plane: trivially visible.
    if (reversed ? nearest_depth >= 1.0 : nearest_depth <= 0.0) return false;

    // Footprint entirely outside the pyramid: its depths do not bound the box.
    if (uv_max.x < 0.0 || uv_min.x > 1.0 || uv_max.y < 0.0 || uv_min.y > 1.0) return false;

    uv_min = clamp(uv_min, vec2(0.0), vec2(1.0));
    uv_max = clamp(uv_max, vec2(0.0), vec2(1.0));

    // Pick the mip where the footprint spans at most 2x2 texels, then reduce those taps.
    vec2 rect_texels = (uv_max - uv_min) * view.pyramid_size;
    float level = ceil(log2(max(max(rect_texels.x, rect_texels.y), 1.0)));
    level = min(level, float(view.mip_count - 1u));

    ivec2 mip_size = max(ivec2(view.pyramid_size) >> int(level), ivec2(1));
    // The mip chain's odd reductions give the last texel of each level extra source
    // rows, so texels do not span uv space uniformly. Map through the uniform mip-0
    // grid instead: texel k covers mip-0 rows [k << level, (k+1) << level), with the
    // last texel absorbing the remainder (handled by the clamp).
    ivec2 texel_min = clamp(ivec2(uv_min * view.pyramid_size) >> int(level), ivec2(0), mip_size - 1);
    ivec2 texel_max = clamp(ivec2(uv_max * view.pyramid_size) >> int(level), ivec2(0), mip_size - 1);

    vec4 taps = vec4(
        texelFetch(hiz_pyramid, texel_min, int(level)).r,
        texelFetch(hiz_pyramid, ivec2(texel_max.x, texel_min.y), int(level)).r,
        texelFetch(hiz_pyramid, ivec2(texel_min.x, texel_max.y), int(level)).r,
        texelFetch(hiz_pyramid, texel_max, int(level)).r);
    if (reversed) {
        float farthest = min(min(taps.x, taps.y), min(taps.z, taps.w));
        return nearest_depth < farthest;
    }
    float farthest = max(max(taps.x, taps.y), max(taps.z, taps.w));
    return nearest_depth > farthest;
}

#endif
