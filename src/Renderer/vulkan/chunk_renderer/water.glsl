#ifndef WATER_GLSL
#define WATER_GLSL

// Volumes, waves, and caustics, shared by the transparent pass and the composite.

#include "meshlet.glsl"
#include "clouds.glsl"
#include "sky.glsl"

// The up face direction, whose surfaces lower and whose waves focus caustics: +y.
const uint up_direction = 2u;
// Must match core.zig's projection near (0.01), assumed by the reverse-Z near/depth linearization.
const float near_plane = 0.01;
// Minimum per-channel absorption so near-white volumes still extinguish slightly.
const float absorption_floor = 0.01;
// Sky pixels hold cleared depth 0.0 (infinite linearized); an entry/exit pair shares this reference.
const float sky_dist = 256.0;
// Clamp sky-referenced distances symmetrically so distant pairs cancel to zero; real backgrounds integrate their true distance.
const float sky_dist_max = 2048.0;
// Clamps the volume integral to f16 range so sky-referenced pairs cancel cleanly.
const float max_optical_depth = 64000.0;

// A wave shorter than this many pixel footprints only aliases: it fades out, and its tilt turns into the glint's
// roughness instead, so the far sea goes soft instead of shimmering.
const float water_wave_min_pixels = 3.0;
// The steepest a wave facet tilts, as a slope (about 25 degrees).
const float max_wave_slope = 0.45;
const float wave_pi = 3.14159265;
const float wave_tau = 6.28318531;
// Each wave layer sums this many octaves, each twice as fine and `WaterParams.octave_gain` as steep as the last.
const uint wave_octaves = 3u;
// The layers read their lattice through a warp of up to `WaterParams.warp_reach` blocks over cells of 2^warp_shift
// blocks, which drifts through its patterns by `WaterParams.warp_phase`, so the scrolling layers bend and churn instead
// of sliding rigidly.
const int warp_shift = 3;
// Caustics: sunlight refracts into the medium by its `refraction_index`, and the surface's crests focus it into bright
// ripples on the bed while its troughs spread it into dimmer bands. The focusing is the waves' curvature, measured over
// `caustic_step` blocks, over a fixed `caustic_focal_depth`: voxel water is too shallow for the true depth to focus
// anything. It rolls off smoothly to at most `caustic_gain` brighter, and dims `caustic_dark_share` as much. The waves
// it reads blur by `caustic_blur` plus `caustic_blur_per_depth` blocks per block of depth, so deep beds show only soft,
// broad ripples; they fade over `caustic_fade_depth` blocks and are skipped past `caustic_reach` from the camera.
const float caustic_step = 0.15;
const float caustic_focal_depth = 1.5;
const float caustic_gain = 1.2;
const float caustic_dark_share = 0.4;
const float caustic_blur = 0.1;
const float caustic_blur_per_depth = 0.06;
const float caustic_fade_depth = 6.0;
const float caustic_reach = 96.0;
// How strongly a medium scatters light forward (the Henyey-Greenstein g), and the share of its scattering that does:
// the rest scatters evenly, so looking toward the sun glows without the glow swamping the view.
const float medium_forward_scatter = 0.5;
const float medium_forward_share = 0.5;
// The volume's shares of the ambient light and the direct sun and moon light it scatters toward the eye. The direct
// share keeps sunlit cloud tops near white instead of clipping, while the small ambient share leaves dark shadows and
// nights.
const float volume_ambient_share = 0.12;
const float volume_direct_share = 0.65;

uint waveHash(ivec2 cell, uint layer, uint seed) {
    uint h = uint(cell.x) * 0x8DA6B343u ^ uint(cell.y) * 0xD8163841u ^ layer * 0xCB1AB31Fu ^ seed * 0x165667B1u;
    h ^= h >> 15u;
    h *= 0x2C1B3C6Du;
    h ^= h >> 12u;
    return h;
}

// Smooth value noise in [0, 1] over world x and z with cells of 2^shift blocks, blending between patterns by the warp
// phase. `p` is world x and z from the camera's whole block; the cell math runs in integers from that block, so it
// stays exact at any distance.
float waveNoise(vec2 p, int shift, uint seed) {
    ivec2 base = pc.globals.water.eye_block;
    ivec2 origin = base >> shift;
    vec2 local = (vec2(base - (origin << shift)) + p) / float(1 << shift);
    ivec2 cell = origin + ivec2(floor(local));
    vec2 f = fract(local);
    vec2 u = f * f * (3.0 - 2.0 * f);
    float time = pc.globals.water.warp_phase;
    uint layer = uint(int(floor(time)));
    float layers[2];
    for (uint index = 0u; index < 2u; index++) {
        float corners[4];
        for (int corner = 0; corner < 4; corner++) corners[corner] = float(waveHash(cell + ivec2(corner & 1, corner >> 1), layer + index, seed) >> 8u) / 16777216.0;
        layers[index] = mix(mix(corners[0], corners[1], u.x), mix(corners[2], corners[3], u.x), u.y);
    }
    return mix(layers[0], layers[1], smoothstep(0.0, 1.0, fract(time)));
}

// Gradient noise at lattice cell `cell` and fraction `f` past it: x its value, about -0.7 to 0.7, and yz its slope per
// lattice cell (Inigo Quilez's analytic derivative of quintic-faded Perlin noise).
vec3 gradientNoise(ivec2 cell, vec2 f, uint seed) {
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    vec2 du = 30.0 * f * f * (f * (f - 2.0) + 1.0);
    vec2 gradients[4];
    float values[4];
    for (int corner = 0; corner < 4; corner++) {
        vec2 offset = vec2(corner & 1, corner >> 1);
        float angle = wave_tau * float(waveHash(cell + ivec2(offset), 0u, seed) >> 8u) / 16777216.0;
        gradients[corner] = vec2(cos(angle), sin(angle));
        values[corner] = dot(gradients[corner], f - offset);
    }
    float k = values[0] - values[1] - values[2] + values[3];
    float value = values[0] + u.x * (values[1] - values[0]) + u.y * (values[2] - values[0]) + u.x * u.y * k;
    vec2 slope = gradients[0] + u.x * (gradients[1] - gradients[0]) + u.y * (gradients[2] - gradients[0])
        + u.x * u.y * (gradients[0] - gradients[1] - gradients[2] + gradients[3]) + du * (u.yx * k + vec2(values[1] - values[0], values[2] - values[0]));
    return vec3(value, slope);
}

// The surface's outward normal at `p`, world x and z from the camera's whole block: the slope of the frame's scrolling
// noise layers (water.zig), read through a drifting warp, times `strength` (the material's `waves`). An octave too
// fine for `footprint` (blocks per pixel) fades out and adds its slope variance to `variance`.
vec3 waveNormal(vec2 p, float footprint, float strength, out float variance) {
    vec2 warped = p + pc.globals.water.warp_reach * (vec2(waveNoise(p, warp_shift, 1u), waveNoise(p, warp_shift, 2u)) * 2.0 - 1.0);
    vec2 slope = vec2(0.0);
    variance = 0.0;
    for (uint index = 0u; index < pc.globals.water.layer_count; index++) {
        WaveLayer layer = pc.globals.water.layers[index];
        // Octave o's lattice is the layer's scaled by 2^o; the whole cells scale in integers, so it stays exact.
        float scale = 1.0;
        float layer_slope = strength * layer.strength;
        for (uint octave = 0u; octave < wave_octaves; octave++) {
            float frequency = layer.frequency * scale;
            float keep = clamp(1.0 / (frequency * footprint * water_wave_min_pixels) - 1.0, 0.0, 1.0);
            variance += (1.0 - keep) * 0.5 * layer_slope * layer_slope;
            if (keep > 0.0) {
                vec2 lattice = layer.offset * scale + warped * frequency;
                vec2 whole = floor(lattice);
                vec3 noise = gradientNoise(layer.cell * int(scale) + ivec2(whole), lattice - whole, index * wave_octaves + octave);
                slope += keep * layer_slope * noise.yz;
            }
            scale *= 2.0;
            layer_slope *= pc.globals.water.octave_gain;
        }
    }
    // The summed layers can tilt a facet past 45 degrees, which catches the sun's glint anywhere on the water instead
    // of only on its path. Real seas rarely tilt past about `max_wave_slope`, so the slope eases toward it.
    slope /= 1.0 + length(slope) / max_wave_slope;
    return normalize(vec3(-slope.x, 1.0, -slope.y));
}

// The outward normal of a waving face of direction `side` at `p` (world position from the camera's whole block): the
// waves of `waveNormal` laid on the face's plane, so top and side faces all ripple.
vec3 faceWaveNormal(uint side, vec3 p, float footprint, float strength, out float variance) {
    uvec3 axes = directionAxes(side);
    vec3 wave = waveNormal(vec2(p[axes.y], p[axes.z]), footprint, strength, variance);
    vec3 normal;
    normal[axes.x] = directionPositive(side) ? wave.y : -wave.y;
    normal[axes.y] = wave.x;
    normal[axes.z] = wave.z;
    return normal;
}

vec2 waveSlope(vec2 p, float footprint, float strength) {
    float variance;
    vec3 normal = waveNormal(p, footprint, strength, variance);
    return -normal.xz / normal.y;
}

// The direction light from unit `to_light` (toward the sun or the moon) travels inside `mat` after its flat
// surface bends it. Call it only with that light above the horizon.
vec3 lightInMedium(Material mat, vec3 to_light) {
    return refract(-to_light, vec3(0.0, 1.0, 0.0), 1.0 / max(mat.refraction_index, 1.0));
}

// How far a sky-referenced distance may run before the clamp: `sky_dist_max`, or as far as the farthest cloud face, so
// a sky-backed cloud's entry and exit faces never clamp to the same value and cancel.
float skyReach() {
    return max(sky_dist_max, pc.globals.clouds.reach);
}

// The ray length from view depth `depth` to the opaque background at raw depth `raw`, with `slant` the ray length per
// unit of view depth. Sky pixels take the `sky_dist` reference instead, clamped so entry and exit pairs cancel.
float backgroundDistance(float raw, float depth, float slant) {
    if (raw > 0.0) return (near_plane / raw - depth) * slant;
    float reach = skyReach();
    return clamp((sky_dist - depth) * slant, -reach, reach);
}

// The camera-relative opaque point at raw depth `raw` along `unit_ray`, the ray's point at one unit of view depth.
// Only meaningful where `raw` is not sky.
vec3 opaquePoint(vec3 unit_ray, float raw) {
    return unit_ray * (near_plane / raw);
}

// The direct-light share a volume face contributes to scattering. Clouds attenuate only by depth below their tops.
float volumeLight(uint material, vec3 frag_pos) {
    if (material == pc.globals.clouds.material && pc.globals.clouds.level_count > 0u) {
        return cloudBottomLight(frag_pos, eyeFraction(pc.globals.views[pc.view]));
    }
    return 1.0;
}

// The depth the sunlight lighting `bed` crossed below a surface at camera-relative height `surface_y`. A bed takes it
// on top of its view ray, seen from above or from inside the medium alike.
float bedDepth(vec3 bed, float surface_y) {
    return max(surface_y - bed.y, 0.0);
}

// The optical depth, per unit of absorption, a face of `mat` at view depth `depth` adds to its pixel: entering (front)
// it adds the material's density over the ray from the face to the opaque background at raw depth `raw`, and exiting
// it subtracts that, so every pair leaves only the part of the ray inside the volume. `slant` is the ray length per
// unit of view depth. The sunlight lighting the bed below a top entry face at height `face_y` crossed the volume above
// the bed, so the bed takes that depth too, unpaired: exit faces behind the bed fail the depth test.
float faceOpticalDepth(Material mat, float raw, float depth, float slant, bool front, bool top, vec3 bed, float face_y) {
    float distance = backgroundDistance(raw, depth, slant) * (front ? 1.0 : -1.0);
    // Only a body with a surface (water) runs on down to its bed. A material without one, like a cloud, is a volume
    // with air below it, so its top faces would add a slab of depth down to the ground that reads as a surface.
    if (front && top && raw > 0.0 && mat.reflectance > 0.0) distance += bedDepth(bed, face_y);
    return clamp(distance * mat.density, -max_optical_depth, max_optical_depth);
}

// Whether the sun can draw caustics on the bed at camera-relative `bed` below a surface of `mat` at camera-relative
// height `surface_y`. The meshlet color view shows none.
bool causticsReach(Material mat, vec3 bed, float surface_y) {
    return bed.y < surface_y && mat.caustics > 0.0 && mat.waves > 0.0 && pc.sun.w > 0.0 && pc.sun.y > 0.0 && length(bed) < caustic_reach && !meshletColorsOn();
}

// How much brighter, relative to its plain lit color, caustics make the bed at camera-relative `bed` below a surface of
// `mat` at camera-relative height `surface_y`: positive under the crests that focus the sunlight, negative under the
// troughs that spread it. The light reaching the bed entered the surface up its refracted path. A surface of slope s
// bends it sideways by about (1 - 1/n) times the focal depth times s, so its density changes by minus that times the
// slope's divergence, the surface's curvature. Call it only where causticsReach.
float causticLight(vec3 bed, float surface_y, Material mat) {
    float depth = surface_y - bed.y;
    vec3 refracted = lightInMedium(mat, pc.sun.xyz);
    vec3 entry = bed - refracted * (depth / -refracted.y);
    vec2 p = entry.xz + eyeFraction(pc.globals.views[pc.view]).xz;
    float footprint = caustic_blur + caustic_blur_per_depth * depth;
    vec2 here = waveSlope(p, footprint, mat.waves);
    float divergence = (waveSlope(p + vec2(caustic_step, 0.0), footprint, mat.waves).x - here.x
        + waveSlope(p + vec2(0.0, caustic_step), footprint, mat.waves).y - here.y) / caustic_step;
    float focus = -(1.0 - 1.0 / max(mat.refraction_index, 1.0)) * caustic_focal_depth * divergence;
    // A smooth roll-off keeps the ripples soft and connected; clamping or picking out folds drew blotches and rings.
    float light = focus / (1.0 + abs(focus));
    if (light < 0.0) light *= caustic_dark_share;
    return mat.caustics * caustic_gain * light * exp(-depth / caustic_fade_depth);
}

// Per-channel extinction per unit of a material's density. It does not depend on position, so a volume's entry and
// exit faces cancel.
vec3 mediumAbsorption(Material mat) {
    return max(vec3(1.0) - mat.volume_color, vec3(absorption_floor));
}

// The light volumes scatter toward the eye, from the same ambient and direct terms as the terrain.
vec3 volumeScatterLight() {
    SkyParams sky = SkyParams(pc.globals.sky);
    return vec3(sky.ambient * volume_ambient_share + (sky.sun_light + sky.moon_light) * volume_direct_share);
}

// The volumes scatter light toward the camera unless `RenderOptions.inside_transparent` leaves them only absorbing.
bool volumesScatter() {
    return (pc.globals.debug_flags & debug_no_volume_scatter) == 0u;
}

// The medium the camera sits in: the world's (water.zig `eyeMedium`), or else a cloud's, which only the GPU knows
// (clouds.glsl `cloudHoldsCamera`). A cloud's upper boundary admits light even though it has no dielectric surface.
EyeMedium cameraMedium() {
    EyeMedium world = pc.globals.water.eye;
    float above;
    if (world.material != eye_material_none || pc.globals.clouds.level_count == 0u || !cloudHoldsCamera(above)) return world;
    return EyeMedium(pc.globals.clouds.material, pc.globals.clouds.material, above, 0u);
}

bool eyeInMedium() {
    return cameraMedium().material != eye_material_none;
}

// Whether the camera's column has an open surface: the one above the camera when it is in a medium.
bool eyeSurfaceOpen() {
    return cameraMedium().surface_material != eye_material_none;
}

// The material of the medium the camera sits in; call it only when eyeInMedium.
Material eyeMedium() {
    return pc.globals.materials.items[cameraMedium().material];
}

// Henyey-Greenstein scattering at `cos_angle` from straight ahead, mixed with even scattering, and normalized so its
// average over all directions is 1.
float mediumScatterPhase(float cos_angle) {
    float g = medium_forward_scatter;
    float spread = 1.0 + g * g - 2.0 * g * cos_angle;
    return mix(1.0, (1.0 - g * g) / (spread * sqrt(spread)), medium_forward_share);
}

// The direct light `strength` from unit `to_light` that the camera's medium `mat` scatters along unit `view_dir`, after
// its surface bends it and its slanted path down from the surface absorbs `vertical` per block of depth crossed straight
// down. An off light (zero strength) adds nothing whatever its refracted path.
vec3 refractedScatter(Material mat, vec3 view_dir, vec3 to_light, float strength, vec3 vertical) {
    vec3 refracted = lightInMedium(mat, to_light);
    return strength * volume_direct_share * mediumScatterPhase(dot(view_dir, -refracted)) * exp(-vertical / max(-refracted.y, 1e-3));
}

// The light the camera's medium scatters toward the camera along unit `view_dir`. Dielectric media attenuate ambient
// light vertically and sunlight along its refracted path. Surfaceless media use the outside terms directly; their local
// attenuation is already integrated in the volume target's second channel.
vec3 eyeMediumLight(vec3 view_dir) {
    Material mat = eyeMedium();
    if (mat.reflectance <= 0.0) return volumeScatterLight();
    SkyParams sky = SkyParams(pc.globals.sky);
    // The extinction straight up to the boundary.
    vec3 vertical = mediumAbsorption(mat) * mat.density * cameraMedium().height;
    vec3 ambient = sky.ambient * volume_ambient_share * exp(-vertical);
    if (!eyeSurfaceOpen()) return ambient;
    return ambient + refractedScatter(mat, view_dir, pc.sun.xyz, sky.sun_light, vertical) +
        refractedScatter(mat, view_dir, sky.moon_dir.xyz, sky.moon_light, vertical);
}

// What the camera's medium scatters toward the camera along unit `view_dir` from far away: the color its fog tends to.
vec3 eyeMediumGlow(vec3 view_dir) {
    vec3 scatter_color = clamp(vec3(1.0) - mediumAbsorption(eyeMedium()), 0.01, 1.0);
    return volumesScatter() ? scatter_color * eyeMediumLight(view_dir) : vec3(0.0);
}

// `color` seen through `distance` blocks of the camera's medium along unit `view_dir`.
vec3 throughEyeMedium(vec3 color, float distance, vec3 view_dir) {
    Material mat = eyeMedium();
    vec3 through = exp(-mediumAbsorption(mat) * mat.density * distance);
    return color * through + eyeMediumGlow(view_dir) * (1.0 - through);
}

#endif
