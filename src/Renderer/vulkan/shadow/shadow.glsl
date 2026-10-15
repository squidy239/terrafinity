#ifndef SHADOW_GLSL
#define SHADOW_GLSL

// Wrap-around cached shadow cascades. Each cascade's map is a toroidal window over a
// world-anchored light-space texel grid, rendered in tiles; a tile that holds no valid
// depth yet makes the fragment fall back to the next coarser cascade. Mirrors
// ShadowRenderer.ShadowParams.

const int max_cascades = 31;

struct ShadowCascade {
    // xyz: light basis, w: camera offset into the window along that axis, in blocks.
    vec4 right;
    vec4 up;
    // w: camera depth offset from the cascade's near plane, in blocks.
    vec4 forward;
    float texel;
    float inv_depth_range;
    float split_radius;
    uint layer;
    // The layer tile holding the window's first tile.
    uint wrap_x;
    uint wrap_y;
    uint pad0;
    uint pad1;
    // One bit per layer tile (y * tiles_per_side + x): set when its depth is usable.
    uvec4 valid[2];
};

// Set 2 is the pushed frame set shared by every chunk pipeline. Binding 0 is the opaque
// depth sampler (transparent only; NULL elsewhere), binding 1 the shadow depth array
// with a comparison sampler, binding 2 the params, binding 3 the occlusion pyramid.
layout(set = 2, binding = 1) uniform sampler2DArrayShadow shadow_map;
layout(set = 2, binding = 2, std430) readonly buffer ShadowParamsBuffer {
    ShadowCascade cascades[max_cascades];
    uint cascade_count;
    uint map_texels;
    uint tile_texels;
    uint tiles_per_side;
    float normal_bias_scale;
    float blur_radius;
    float blend_fraction;
    float fade_start;
    float fade_end;
    float shadow_strength;
    uint debug_colors;
    uint pad0;
} shadow_params;

int shadowCascadeIndex(vec3 pos_rel) {
    float d = length(pos_rel);
    int cascade = 0;
    for (int i = 0; i < int(shadow_params.cascade_count) - 1; i++) {
        if (d < shadow_params.cascades[i].split_radius) break;
        cascade = i + 1;
    }
    return cascade;
}

vec3 cascadeDebugColor(int cascade) {
    const vec3 colors[8] = vec3[8](
        vec3(1.0, 0.3, 0.3),
        vec3(0.3, 1.0, 0.3),
        vec3(0.3, 0.3, 1.0),
        vec3(1.0, 1.0, 0.3),
        vec3(1.0, 0.7, 0.3),
        vec3(0.3, 1.0, 1.0),
        vec3(1.0, 0.3, 1.0),
        vec3(0.8, 0.8, 0.8)
    );
    // Later cycles darken so neighbouring cascades never share a color.
    return colors[cascade % 8] * (1.0 - 0.2 * float(cascade / 8));
}

// Cheap per-fragment hash; decorrelates neighbouring pixels' tap patterns so the PCF
// kernel averages into a smooth gradient instead of banding into parallel lines.
float shadowHash(vec2 p) {
    return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
}

bool shadowTileValid(ShadowCascade cascade, uvec2 tile) {
    uint index = tile.y * shadow_params.tiles_per_side + tile.x;
    uint word = index >> 5u;
    return (cascade.valid[word >> 2u][word & 3u] & (1u << (index & 31u))) != 0u;
}

// Averages the comparison over a 16-sample golden-spiral PCF kernel, rotated per
// fragment. Returns -1.0 when the cascade has no valid depth for p, 1.0 when p lies
// outside its depth range.
float sampleShadowCascade(int cascade_index, vec3 p) {
    ShadowCascade cascade = shadow_params.cascades[cascade_index];
    float map_texels = float(shadow_params.map_texels);
    vec2 texel_pos = vec2(dot(p, cascade.right.xyz) + cascade.right.w, dot(p, cascade.up.xyz) + cascade.up.w) / cascade.texel;
    if (any(lessThan(texel_pos, vec2(0.0))) || any(greaterThanEqual(texel_pos, vec2(map_texels)))) return -1.0;

    uvec2 wrap = uvec2(cascade.wrap_x, cascade.wrap_y);
    uvec2 tile = (uvec2(texel_pos) / shadow_params.tile_texels + wrap) % shadow_params.tiles_per_side;
    if (!shadowTileValid(cascade, tile)) return -1.0;

    float depth = (dot(p, cascade.forward.xyz) + cascade.forward.w) * cascade.inv_depth_range;
    if (depth < 0.0 || depth > 1.0) return 1.0;

    // Taps stay inside the window, since past its edge the layer holds the opposite
    // edge's world tiles. The sampler repeats, so the wrap offset carries taps across
    // the layer edge like the window does.
    vec2 window_uv = texel_pos / map_texels;
    vec2 wrap_uv = vec2(wrap * shadow_params.tile_texels) / map_texels;
    vec2 edge_uv = vec2(0.5 / map_texels);
    // Blur radius is in world blocks, so the penumbra matches across cascades.
    float pcf_uv = shadow_params.blur_radius / (cascade.texel * map_texels);

    // Golden angle pi*(3-sqrt(5)): successive taps spread evenly over the disk.
    const float golden_angle = 2.399963229728653;
    const int tap_count = 16;
    float rotation = shadowHash(gl_FragCoord.xy + float(cascade_index) * 31.0) * 6.283185307179586;

    float shadow = 0.0;
    for (int i = 0; i < tap_count; i++) {
        float angle = rotation + golden_angle * float(i);
        float radius = sqrt((float(i) + 0.5) / float(tap_count));
        vec2 offset = vec2(cos(angle), sin(angle)) * radius * pcf_uv;
        vec2 uv = clamp(window_uv + offset, edge_uv, 1.0 - edge_uv) + wrap_uv;
        shadow += texture(shadow_map, vec4(uv, float(cascade.layer), depth));
    }
    return shadow / float(tap_count);
}

// Returns the shadow factor in [0,1]: 1.0 fully lit, 0.0 fully shadowed.
// `normal` and `ndotl` feed the normal-offset bias; ndotl is the Lambert term
// dot(normal, -sun_dir) passed by the callers.
float sampleShadow(vec3 pos_rel, vec3 normal, float ndotl) {
    int count = int(shadow_params.cascade_count);
    if (count == 0) return 1.0;
    // Past the far fade the result is lit; returning early also keeps the fade's
    // smoothstep away from coinciding edges (last_cascade_fade = 1).
    float d = length(pos_rel);
    if (d >= shadow_params.fade_end) return 1.0;

    int cascade = shadowCascadeIndex(pos_rel);

    // Outward-normal bias so the surface's own shadow texel does not self-shadow; the
    // /max(ndotl, 0.2) divisor adds more bias for grazing surfaces. The bias comes from
    // the classified cascade, so a coarser fallback may self-shadow slightly.
    float texel = shadow_params.cascades[cascade].texel;
    float bias = min(shadow_params.normal_bias_scale * texel / max(ndotl, 0.2), texel * 3.0);
    vec3 p = pos_rel - normal * bias;

    float factor = sampleShadowCascade(cascade, p);
    while (factor < 0.0 && cascade < count - 1) {
        cascade++;
        factor = sampleShadowCascade(cascade, p);
    }
    if (factor < 0.0) return 1.0;

    // Blend band: cross-fade with the next cascade around each split so the texel size
    // change does not show a hard seam. The cross-fade completes exactly at the split
    // (t = 1), where shadowCascadeIndex flips over to the next cascade. Skipped at
    // blend 0 (smoothstep's edges would coincide, which is undefined).
    if (cascade < count - 1 && shadow_params.blend_fraction > 0.0) {
        float split = shadow_params.cascades[cascade].split_radius;
        float band = split * shadow_params.blend_fraction;
        float t = smoothstep(split - band, split, d);
        float next_factor = t > 0.0 ? sampleShadowCascade(cascade + 1, p) : -1.0;
        if (next_factor >= 0.0) factor = mix(factor, next_factor, t);
    }

    // Far fade: beyond the last split the map only covers the sphere, so fade to lit.
    if (d > shadow_params.fade_start) {
        float fade = 1.0 - smoothstep(shadow_params.fade_start, shadow_params.fade_end, d);
        factor = mix(1.0, factor, fade);
    }

    return mix(1.0, factor, shadow_params.shadow_strength);
}

#endif
