#ifndef SHADOW_GLSL
#define SHADOW_GLSL

// Wrap-around cached shadow cascades: each cascade's map is a toroidal window over a
// world-anchored light-space texel grid, rendered in tiles. A tile without valid depth falls back to a coarser cascade.

// Must equal Csm.max_cascades: ShadowRenderer.zig's ShadowParams size asserts fail on a mismatch.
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
layout(set = 1, binding = 1) uniform sampler2DArrayShadow shadow_map;
layout(set = 1, binding = 2, std140) uniform ShadowParamsBuffer {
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
    // Shadow cell size in blocks for pixelated shadows; 0 disables it.
    float pixel_size;
    // xyz: camera position modulo pixel_size, so camera-relative cells line up with the world grid.
    vec4 pixel_offset;
    // xyz: the world cell holding the camera, so a cell's noise stays fixed as the camera moves.
    ivec4 pixel_cell;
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

// Hash of a world cell in [0,1), so every fragment of a pixelated shadow cell shares its kernel.
float shadowCellHash(ivec3 cell) {
    uvec3 bits = uvec3(cell);
    uint h = bits.x * 0x9E3779B1u ^ bits.y * 0x85EBCA77u ^ bits.z * 0xC2B2AE3Du;
    h ^= h >> 15u;
    h *= 0x2545F491u;
    h ^= h >> 13u;
    return float(h) * 2.3283064365386963e-10; // 1 / 2^32
}

// Interleaved gradient noise (Jimenez 2014) in [0,1). Neighbouring pixels get evenly spread values,
// which hides the rotated kernel's sampling noise far better than a white-noise hash.
float interleavedGradientNoise(vec2 pixel) {
    return fract(52.9829189 * fract(dot(pixel, vec2(0.06711056, 0.00583715))));
}

bool shadowTileValid(int cascade_index, uvec2 tile) {
    uint index = tile.y * shadow_params.tiles_per_side + tile.x;
    uint word = index >> 5u;
    return (shadow_params.cascades[cascade_index].valid[word >> 2u][word & 3u] & (1u << (index & 31u))) != 0u;
}

// Precomputed golden-spiral tap offsets: radius sqrt((k + 0.5) / 12) * (cos, sin) of golden_angle * k,
// so the per-fragment rotation is one 2x2 matrix instead of two transcendentals per tap.
const vec2 pcf_disk[12] = vec2[12](
    vec2(0.2041241, 0.0000000), vec2(-0.3643793, -0.7015894), vec2(0.7905568, 0.2887096), vec2(-0.8224423, 0.3394928),
    vec2(0.3964710, -0.8472371), vec2(-0.2606993, 0.2388219), vec2(0.0399041, -0.4546878), vec2(0.3285946, 0.4285933),
    vec2(-0.6030114, -0.1066641), vec2(0.5712249, -0.3633668), vec2(-0.1910633, 0.7107471), vec2(0.2929832, 0.9340740)
);
// Probes that all agree end the kernel early, and most fragments are fully lit or fully shadowed.
// They are the innermost tap and four outer taps (spiral k = 7..10, radius 0.79 to 0.94), one per quadrant.
const int pcf_probe_count = 5;
// Scales the kernel noise into the cascade-blend pick. Any large non-integer works.
const float shadow_blend_noise_scale = 113.0;

// Where a surface point lands in one cascade's map, ready for comparison taps.
struct ShadowLookup {
    vec2 window_uv;
    vec2 wrap_uv;
    // World blocks per texel.
    float texel;
    float layer;
    float depth;
};

// Returns false with no valid depth for the point. The normal-offset bias uses this cascade's own
// texel, so a coarser cascade does not self-shadow; the divisor adds bias for grazing surfaces.
// Fields are read one at a time instead of copying the cascade, which would keep all of it in registers.
bool lookupShadowCascade(int cascade_index, vec3 pos_rel, vec3 normal, float ndotl, out ShadowLookup lookup) {
    float texel = shadow_params.cascades[cascade_index].texel;
    float map_texels = float(shadow_params.map_texels);
    float bias = min(shadow_params.normal_bias_scale * texel / max(ndotl, 0.2), texel * 3.0);
    vec3 p = pos_rel - normal * bias;
    vec4 right = shadow_params.cascades[cascade_index].right;
    vec4 up = shadow_params.cascades[cascade_index].up;
    vec2 texel_pos = vec2(dot(p, right.xyz) + right.w, dot(p, up.xyz) + up.w) / texel;
    if (any(lessThan(texel_pos, vec2(0.0))) || any(greaterThanEqual(texel_pos, vec2(map_texels)))) return false;

    uvec2 wrap = uvec2(shadow_params.cascades[cascade_index].wrap_x, shadow_params.cascades[cascade_index].wrap_y);
    uvec2 tile = (uvec2(texel_pos) / shadow_params.tile_texels + wrap) % shadow_params.tiles_per_side;
    if (!shadowTileValid(cascade_index, tile)) return false;

    // p outside the depth range is lit: depth 0 passes the less-or-equal comparison everywhere.
    vec4 forward = shadow_params.cascades[cascade_index].forward;
    float depth = (dot(p, forward.xyz) + forward.w) * shadow_params.cascades[cascade_index].inv_depth_range;
    lookup.depth = depth < 0.0 || depth > 1.0 ? 0.0 : depth;
    lookup.window_uv = texel_pos / map_texels;
    lookup.wrap_uv = vec2(wrap * shadow_params.tile_texels) / map_texels;
    lookup.texel = texel;
    lookup.layer = float(shadow_params.cascades[cascade_index].layer);
    return true;
}

// The world radius one cascade's filter actually covers: a single bilinear comparison already spans
// about a texel, so a blur below that cannot get any sharper.
float shadowFootprint(ShadowLookup lookup) {
    return max(shadow_params.blur_radius, lookup.texel);
}

float shadowTap(ShadowLookup lookup, vec2 offset_uv) {
    // The repeating sampler carries taps across a layer edge like the window wraps.
    vec2 edge_uv = vec2(0.5 / float(shadow_params.map_texels));
    vec2 uv = clamp(lookup.window_uv + offset_uv, edge_uv, 1.0 - edge_uv) + lookup.wrap_uv;
    return texture(shadow_map, vec4(uv, lookup.layer, lookup.depth));
}

// Averages a rotated golden-spiral kernel of `radius` world blocks in one cascade. noise in [0,1)
// picks the disk rotation.
float shadowKernel(ShadowLookup lookup, float radius, float noise) {
    // The comparison filter resolves only texel-scale tap separation, so a kernel that fits inside
    // one texel collapses to its center.
    if (radius <= lookup.texel) return shadowTap(lookup, vec2(0.0));
    float radius_uv = radius / (lookup.texel * float(shadow_params.map_texels));

    float rotation = noise * 6.283185307179586;
    float cr = cos(rotation);
    float sr = sin(rotation);
    mat2 rotation_matrix = mat2(cr, sr, -sr, cr) * radius_uv;

    float shadow = 0.0;
    for (int i = 0; i < pcf_disk.length(); i++) {
        if (i == pcf_probe_count && (shadow == 0.0 || shadow == float(pcf_probe_count))) return shadow / float(pcf_probe_count);
        shadow += shadowTap(lookup, rotation_matrix * pcf_disk[i]);
    }
    return shadow / float(pcf_disk.length());
}

// Snaps pos_rel along the face to the center of its pixel_size world cell, so the whole cell shades
// as one shadow pixel, and returns kernel noise fixed per cell. The normal component stays on the face.
vec3 pixelateShadow(vec3 pos_rel, vec3 normal, out float noise) {
    float size = shadow_params.pixel_size;
    vec3 grid_pos = (pos_rel + shadow_params.pixel_offset.xyz) / size;
    // The face lies on a cell boundary along its normal; step half a cell outward to pick one side.
    vec3 cell = floor(grid_pos - normal * 0.5);
    ivec3 world_cell = ivec3(cell) + shadow_params.pixel_cell.xyz;
    noise = shadowCellHash(world_cell);
    vec3 snapped = (cell + 0.5) * size - shadow_params.pixel_offset.xyz;
    return mix(snapped, pos_rel, abs(normal));
}

// Returns the shadow factor in [0,1]: 1.0 fully lit, 0.0 fully shadowed. `ndotl` is the
// Lambert term dot(normal, -sun_dir) passed by the callers. Without `filtered` it takes one comparison tap of one
// cascade, for geometry too small and busy to show a soft penumbra, such as grass blades.
float sampleShadow(vec3 pos_rel, vec3 normal, float ndotl, bool filtered) {
    int count = int(shadow_params.cascade_count);
    if (count == 0) return 1.0;
    float noise = interleavedGradientNoise(gl_FragCoord.xy);
    if (shadow_params.pixel_size > 0.0) pos_rel = pixelateShadow(pos_rel, normal, noise);
    // Past the far fade the result is lit. The early return also keeps the fade's smoothstep
    // away from coinciding edges (last_cascade_fade = 1).
    float d = length(pos_rel);
    if (d >= shadow_params.fade_end) return 1.0;

    // A face turned from the sun lies behind its own block's lit face, so it needs no taps.
    float factor = 0.0;
    if (ndotl > 0.0) {
        // A tile without valid depth falls back to the next coarser cascade.
        ShadowLookup near;
        int cascade = shadowCascadeIndexDist(d);
        for (; cascade < count; cascade++) {
            if (lookupShadowCascade(cascade, pos_rel, normal, ndotl, near)) break;
        }
        if (cascade == count) return 1.0;

        // Over the outer part of this cascade's radial range, each pixel filters the next cascade
        // with probability `blend`, so the texel-size change dithers out instead of showing a seam.
        // Picking one cascade per pixel runs one kernel, where cross-fading ran two.
        // blend_fraction is that part's share of the range.
        float radius = shadow_params.blur_radius;
        if (filtered && cascade < count - 1 && shadow_params.blend_fraction > 0.0) {
            float split = shadow_params.cascades[cascade].split_radius;
            float inner = cascade == 0 ? 0.0 : shadow_params.cascades[cascade - 1].split_radius;
            float band = (split - inner) * shadow_params.blend_fraction;
            float blend = smoothstep(split - band, split, d);
            // A scaled copy of the rotation noise, so the pick does not repeat the kernel's rotation pattern.
            bool pick_far = fract(noise * shadow_blend_noise_scale) < blend;
            ShadowLookup far;
            if (pick_far && lookupShadowCascade(cascade + 1, pos_rel, normal, ndotl, far)) {
                near = far;
                radius = shadowFootprint(far);
            } else {
                // The near kernel widens toward the far footprint across the band, so the penumbra keeps one width.
                float far_footprint = max(shadow_params.blur_radius, shadow_params.cascades[cascade + 1].texel);
                radius = mix(shadow_params.blur_radius, far_footprint, blend);
            }
        }
        factor = filtered ? shadowKernel(near, radius, noise) : shadowTap(near, vec2(0.0));
    }

    // Far fade: beyond the last split the map only covers the sphere, so fade to lit.
    if (d > shadow_params.fade_start) {
        float fade = 1.0 - smoothstep(shadow_params.fade_start, shadow_params.fade_end, d);
        factor = mix(1.0, factor, fade);
    }

    return mix(1.0, factor, shadow_params.shadow_strength);
}

#endif
