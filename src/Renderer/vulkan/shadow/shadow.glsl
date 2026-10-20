#ifndef SHADOW_GLSL
#define SHADOW_GLSL

// Wrap-around cached shadow cascades: each cascade's map is a toroidal window over a
// world-anchored light-space texel grid, rendered in tiles. A tile without valid depth falls back to a coarser cascade.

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

// Set 2 is the pushed frame set shared by every chunk pipeline: binding 0 opaque depth,
// binding 1 the shadow array + comparison sampler, binding 2 the params, binding 3 the occlusion pyramid.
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

int shadowCascadeIndexDist(float d) {
    int cascade = 0;
    for (int i = 0; i < int(shadow_params.cascade_count) - 1; i++) {
        if (d < shadow_params.cascades[i].split_radius) break;
        cascade = i + 1;
    }
    return cascade;
}

int shadowCascadeIndex(vec3 pos_rel) {
    return shadowCascadeIndexDist(length(pos_rel));
}

vec3 cascadeDebugColor(int cascade) {
    const vec3 colors[8] = vec3[8](
        vec3(1.0, 0.3, 0.3), vec3(0.3, 1.0, 0.3), vec3(0.3, 0.3, 1.0), vec3(1.0, 1.0, 0.3),
        vec3(1.0, 0.7, 0.3), vec3(0.3, 1.0, 1.0), vec3(1.0, 0.3, 1.0), vec3(0.8, 0.8, 0.8)
    );
    // Later cycles darken so neighbouring cascades never share a color.
    return colors[cascade % 8] * (1.0 - 0.2 * float(cascade / 8));
}

// Cheap per-fragment hash in [0,1). It decorrelates neighbouring pixels' tap patterns.
// Integer mixing avoids a transcendental and the precision loss of a large-multiply float hash.
float shadowHash(vec2 p) {
    uvec2 bits = uvec2(p);
    uint h = bits.x * 0x9E3779B1u ^ bits.y * 0x85EBCA77u;
    h ^= h >> 15u;
    h *= 0x2545F491u;
    h ^= h >> 13u;
    return float(h) * 2.3283064365386963e-10; // 1 / 2^32
}

bool shadowTileValid(ShadowCascade cascade, uvec2 tile) {
    uint index = tile.y * shadow_params.tiles_per_side + tile.x;
    uint word = index >> 5u;
    return (cascade.valid[word >> 2u][word & 3u] & (1u << (index & 31u))) != 0u;
}

// Precomputed golden-spiral tap offsets: radius * (cos, sin) of golden_angle * i, so the
// per-fragment rotation is one 2x2 matrix instead of two transcendentals per tap.
const vec2 pcf_disk[16] = vec2[16](
    vec2(0.1767767, 0.0000000), vec2(0.2537302, 0.8089320), vec2(-0.7647459, -0.4431859), vec2(0.8971340, -0.1972324),
    vec2(-0.5475069, 0.7787722), vec2(-0.2257722, 0.2068258), vec2(0.0345581, -0.3937712), vec2(0.2845712, 0.3711728),
    vec2(-0.5222232, -0.0923739), vec2(0.4946954, -0.3146847), vec2(-0.1654659, 0.6155250), vec2(-0.3155615, -0.6075944),
    vec2(0.6846422, 0.2500302), vec2(-0.7122561, 0.2940090), vec2(0.3433545, -0.7337286), vec2(-0.1264868, -0.9760897)
);
// Probes that all agree end the kernel early, and most fragments are fully lit or fully shadowed.
// They are the innermost tap and four outer taps (radius 0.85 to 0.95), one per quadrant.
const int pcf_probe_count = 5;

// Where p lands in one cascade's map, ready for comparison taps.
struct ShadowLookup {
    vec2 window_uv;
    vec2 wrap_uv;
    // The kernel radius in uv. Blur radius is in world blocks, so the penumbra matches across cascades.
    float pcf_uv;
    float layer;
    float depth;
};

// Returns false with no valid depth for p.
bool lookupShadowCascade(int cascade_index, vec3 p, out ShadowLookup lookup) {
    ShadowCascade cascade = shadow_params.cascades[cascade_index];
    float map_texels = float(shadow_params.map_texels);
    vec2 texel_pos = vec2(dot(p, cascade.right.xyz) + cascade.right.w, dot(p, cascade.up.xyz) + cascade.up.w) / cascade.texel;
    if (any(lessThan(texel_pos, vec2(0.0))) || any(greaterThanEqual(texel_pos, vec2(map_texels)))) return false;

    uvec2 wrap = uvec2(cascade.wrap_x, cascade.wrap_y);
    uvec2 tile = (uvec2(texel_pos) / shadow_params.tile_texels + wrap) % shadow_params.tiles_per_side;
    if (!shadowTileValid(cascade, tile)) return false;

    // p outside the depth range is lit: depth 0 passes the less-or-equal comparison everywhere.
    float depth = (dot(p, cascade.forward.xyz) + cascade.forward.w) * cascade.inv_depth_range;
    lookup.depth = depth < 0.0 || depth > 1.0 ? 0.0 : depth;
    lookup.window_uv = texel_pos / map_texels;
    lookup.wrap_uv = vec2(wrap * shadow_params.tile_texels) / map_texels;
    // The comparison filter resolves only texel-scale tap separation, so a kernel that fits
    // inside one texel (a far cascade's texels are huge) collapses to its center.
    lookup.pcf_uv = shadow_params.blur_radius < cascade.texel ? 0.0 : shadow_params.blur_radius / (cascade.texel * map_texels);
    lookup.layer = float(cascade.layer);
    return true;
}

float shadowTap(ShadowLookup lookup, vec2 offset) {
    // The repeating sampler carries taps across a layer edge like the window wraps.
    vec2 edge_uv = vec2(0.5 / float(shadow_params.map_texels));
    vec2 uv = clamp(lookup.window_uv + offset * lookup.pcf_uv, edge_uv, 1.0 - edge_uv) + lookup.wrap_uv;
    return texture(shadow_map, vec4(uv, lookup.layer, lookup.depth));
}

// Averages a rotated golden-spiral kernel whose taps each read `near` or, with probability
// `blend`, `far`, so a cascade cross-fade costs one kernel instead of two.
float shadowKernel(ShadowLookup near, ShadowLookup far, float blend) {
    // A collapsed near kernel costs one tap unless a blended far kernel needs the disk.
    if (near.pcf_uv == 0.0 && (blend == 0.0 || far.pcf_uv == 0.0)) {
        float near_tap = shadowTap(near, vec2(0.0));
        return blend == 0.0 ? near_tap : mix(near_tap, shadowTap(far, vec2(0.0)), blend);
    }

    // The disk rotation and each tap's cascade vary per fragment.
    float rotation = shadowHash(gl_FragCoord.xy) * 6.283185307179586;
    float cr = cos(rotation);
    float sr = sin(rotation);
    mat2 rotation_matrix = mat2(cr, sr, -sr, cr);
    float dither = shadowHash(gl_FragCoord.xy + 31.0);

    float shadow = 0.0;
    for (int i = 0; i < pcf_disk.length(); i++) {
        if (i == pcf_probe_count && (shadow == 0.0 || shadow == float(pcf_probe_count))) return shadow / float(pcf_probe_count);
        // A golden-ratio sequence spreads each cascade's share of taps evenly over the disk.
        bool use_far = fract(dither + float(i) * 0.6180339887) < blend;
        shadow += shadowTap(use_far ? far : near, rotation_matrix * pcf_disk[i]);
    }
    return shadow / float(pcf_disk.length());
}

// Returns the shadow factor in [0,1]: 1.0 fully lit, 0.0 fully shadowed. `ndotl` is the
// Lambert term dot(normal, -sun_dir) passed by the callers.
float sampleShadow(vec3 pos_rel, vec3 normal, float ndotl) {
    int count = int(shadow_params.cascade_count);
    if (count == 0) return 1.0;
    // Past the far fade the result is lit. The early return also keeps the fade's smoothstep
    // away from coinciding edges (last_cascade_fade = 1).
    float d = length(pos_rel);
    if (d >= shadow_params.fade_end) return 1.0;

    // A face turned from the sun lies behind its own block's lit face, so it needs no taps.
    float factor = 0.0;
    if (ndotl > 0.0) {
        int cascade = shadowCascadeIndexDist(d);

        // Outward-normal bias so the surface's own texel does not self-shadow. The divisor adds
        // more bias for grazing surfaces. The bias comes from the classified cascade, so a coarser
        // fallback may self-shadow slightly.
        float texel = shadow_params.cascades[cascade].texel;
        float bias = min(shadow_params.normal_bias_scale * texel / max(ndotl, 0.2), texel * 3.0);
        vec3 p = pos_rel - normal * bias;

        // A tile without valid depth falls back to the next coarser cascade.
        ShadowLookup near;
        for (; cascade < count; cascade++) {
            if (lookupShadowCascade(cascade, p, near)) break;
        }
        if (cascade == count) return 1.0;

        // Cross-fade with the next cascade around each split so the texel-size change does not
        // show a seam. Skipped at blend 0, where smoothstep's edges would coincide.
        float blend = 0.0;
        ShadowLookup far = near;
        if (cascade < count - 1 && shadow_params.blend_fraction > 0.0) {
            float split = shadow_params.cascades[cascade].split_radius;
            float band = split * shadow_params.blend_fraction;
            blend = smoothstep(split - band, split, d);
            if (blend > 0.0 && !lookupShadowCascade(cascade + 1, p, far)) blend = 0.0;
        }
        factor = shadowKernel(near, far, blend);
    }

    // Far fade: beyond the last split the map only covers the sphere, so fade to lit.
    if (d > shadow_params.fade_start) {
        float fade = 1.0 - smoothstep(shadow_params.fade_start, shadow_params.fade_end, d);
        factor = mix(1.0, factor, fade);
    }

    return mix(1.0, factor, shadow_params.shadow_strength);
}

#endif
