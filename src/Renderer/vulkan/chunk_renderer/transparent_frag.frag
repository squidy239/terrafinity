#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"
#include "sky.glsl"

// The pass depth-tests against the opaque depth with no depth write and never discards,
// so the early test only skips the body for fragments opaque geometry already hides.
// The volume's exit faces are dropped by that same test either way.
layout(early_fragment_tests) in;

layout(location = 0) out vec4 out_accum;
layout(location = 1) out vec4 out_reveal;
layout(location = 2) out float out_volume;

layout(location = 2) perprimitiveEXT flat in uint face_info;
layout(set = 0, binding = 0) uniform sampler2D textures[];
layout(set = 1, binding = 0) uniform sampler2D opaque_depth_texture;
// The opaque scene and sky, which reflective surfaces reflect (sceneReflection).
layout(set = 1, binding = 4) uniform sampler2D scene_color_texture;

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

// The direction whose faces waves tilt: +y.
const uint up_direction = 2u;
// The reflection march: its first step in blocks, each step's growth, its step count (so it reaches about 300
// blocks), the bisection steps that refine a hit, how far past a surface, in steps, a ray still counts as hitting it,
// and the share of the screen at its edges over which reflections fade out.
const float reflection_first_step = 0.25;
const float reflection_step_growth = 1.18;
const uint reflection_steps = 32u;
const uint reflection_refine_steps = 4u;
const float reflection_thickness = 2.0;
const float reflection_edge_fade = 0.08;
// A wave shorter than this many pixel footprints only aliases: it fades out, and its tilt turns into the glint's
// roughness instead, so the far sea goes soft instead of shimmering.
const float water_wave_min_pixels = 3.0;
// The glint's roughness (Beckmann slope variance) where every wave resolves, its strength cap, and a floor on the view
// cosine that keeps grazing glints finite.
const float glint_base_roughness = 0.004;
const float glint_max = 0.8;
// The steepest a wave facet tilts, as a slope (about 25 degrees).
const float max_wave_slope = 0.45;
const float glint_min_view = 0.05;
const float wave_pi = 3.14159265;
const float wave_tau = 6.28318531;
// Each wave layer sums this many octaves, each twice as fine and `WaterParams.octave_gain` as steep as the last.
const uint wave_octaves = 3u;
// The layers read their lattice through a warp of up to `WaterParams.warp_reach` blocks over cells of 2^warp_shift
// blocks, which drifts through its patterns by `WaterParams.warp_phase`, so the scrolling layers bend and churn instead
// of sliding rigidly.
const int warp_shift = 3;
// Foam gathers where the scene lies within `foam_reach` blocks behind the face, in patches of noise with
// `foam_frequency` cells per block that drift at `foam_drift` blocks per second.
const float foam_reach = 0.9;
const float foam_frequency = 2.0;
const float foam_drift = 0.15;
const vec3 foam_albedo = vec3(0.9, 0.93, 0.95);
// Caustics: sunlight refracts into water by its index (1.33), and the surface's crests focus it into bright ripples on
// the bed while its troughs spread it into dimmer bands. The focusing is the waves' curvature, measured over
// `caustic_step` blocks, over a fixed `caustic_focal_depth`: voxel water is too shallow for the true depth to focus
// anything. It rolls off smoothly to at most `caustic_gain` brighter, and dims `caustic_dark_share` as much. The waves
// it reads blur by `caustic_blur` plus `caustic_blur_per_depth` blocks per block of depth, so deep beds show only soft,
// broad ripples; they fade over `caustic_fade_depth` blocks and are skipped past `caustic_reach` from the camera.
const float caustic_index = 1.33;
const float caustic_step = 0.15;
const float caustic_focal_depth = 1.5;
const float caustic_gain = 1.2;
const float caustic_dark_share = 0.4;
const float caustic_blur = 0.1;
const float caustic_blur_per_depth = 0.06;
const float caustic_fade_depth = 6.0;
const float caustic_reach = 96.0;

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

vec2 waveSlope(vec2 p, float footprint, float strength) {
    float variance;
    vec3 normal = waveNormal(p, footprint, strength, variance);
    return -normal.xz / normal.y;
}

// How much brighter, relative to its plain lit color, caustics make the bed at camera-relative `bed` below a surface at
// camera-relative height `surface_y` with wave strength `strength`: positive under the crests that focus the sunlight,
// negative under the troughs that spread it. The light reaching the bed entered the surface up its refracted path. A
// surface of slope s bends it sideways by about (1 - 1/n) times the focal depth times s, so its density changes by
// minus that times the slope's divergence, the surface's curvature.
float causticLight(vec3 bed, float surface_y, float strength) {
    float depth = surface_y - bed.y;
    if (depth <= 0.0 || pc.sun.y <= 0.0) return 0.0;
    vec3 refracted = refract(-pc.sun.xyz, vec3(0.0, 1.0, 0.0), 1.0 / caustic_index);
    vec3 entry = bed - refracted * (depth / -refracted.y);
    vec2 p = entry.xz + eyeFraction(pc.globals.views[pc.view]).xz;
    float footprint = caustic_blur + caustic_blur_per_depth * depth;
    vec2 here = waveSlope(p, footprint, strength);
    float divergence = (waveSlope(p + vec2(caustic_step, 0.0), footprint, strength).x - here.x
        + waveSlope(p + vec2(0.0, caustic_step), footprint, strength).y - here.y) / caustic_step;
    float focus = -(1.0 - 1.0 / caustic_index) * caustic_focal_depth * divergence;
    // A smooth roll-off keeps the ripples soft and connected; clamping or picking out folds drew blotches and rings.
    float light = focus / (1.0 + abs(focus));
    if (light < 0.0) light *= caustic_dark_share;
    return caustic_gain * light * exp(-depth / caustic_fade_depth);
}

// Foam's density at `p`, world x and z from the camera's whole block, where the scene lies `behind` blocks behind the
// face: thick right at whatever pokes through, breaking into drifting patches farther out, gone past `foam_reach`.
float foamDensity(vec2 p, float behind, float amount) {
    vec2 lattice = p * foam_frequency + pc.globals.water.time * foam_drift * foam_frequency;
    vec2 whole = floor(lattice);
    float noise = 0.5 + gradientNoise(pc.globals.water.eye_block * int(foam_frequency) + ivec2(whole), lattice - whole, 99u).x;
    float near = 1.0 - smoothstep(0.0, foam_reach, behind);
    return amount * clamp((near * 1.6 - (1.0 - noise)) * 3.0, 0.0, 1.0);
}

// The opaque scene's color where a ray from camera-relative `origin` along unit `direction` first passes behind it,
// in rgb, with how much to trust it in a: none for a ray that leaves the screen, reaches the sky, or runs out of steps,
// fading near the screen's edge and toward the march's end, so the sky reflection takes over smoothly.
vec4 sceneReflection(vec3 origin, vec3 direction) {
    View view = pc.globals.views[pc.view];
    vec2 size = vec2(textureSize(scene_color_texture, 0));
    float step_length = reflection_first_step;
    vec3 previous = origin;
    for (uint step = 0u; step < reflection_steps; step++) {
        vec3 point = previous + direction * step_length;
        vec4 clip = view.projview * vec4(point, 1.0);
        if (clip.w <= near_plane) return vec4(0.0);
        vec2 uv = clip.xy / clip.w * 0.5 + 0.5;
        if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) return vec4(0.0);
        float raw = texelFetch(opaque_depth_texture, ivec2(uv * size), 0).r;
        float behind = clip.w - near_plane / max(raw, 1e-12);
        if (raw > 0.0 && behind > 0.0) {
            // A ray passing far behind a surface went under an overhang, not into it.
            if (behind > reflection_thickness * step_length) return vec4(0.0);
            // Bisect back toward the crossing.
            vec3 low = previous, high = point;
            for (uint refine = 0u; refine < reflection_refine_steps; refine++) {
                vec3 middle = 0.5 * (low + high);
                vec4 middle_clip = view.projview * vec4(middle, 1.0);
                vec2 middle_uv = middle_clip.xy / middle_clip.w * 0.5 + 0.5;
                float middle_raw = texelFetch(opaque_depth_texture, ivec2(clamp(middle_uv, 0.0, 1.0) * size), 0).r;
                bool past = middle_raw > 0.0 && middle_clip.w > near_plane / max(middle_raw, 1e-12);
                if (past) high = middle;
                else low = middle;
                uv = past ? middle_uv : uv;
            }
            vec2 edge = min(uv, 1.0 - uv) / reflection_edge_fade;
            float trust = clamp(min(edge.x, edge.y), 0.0, 1.0) * (1.0 - float(step) / float(reflection_steps));
            return vec4(texelFetch(scene_color_texture, ivec2(clamp(uv, 0.0, 1.0) * size), 0).rgb, trust);
        }
        previous = point;
        step_length *= reflection_step_growth;
    }
    return vec4(0.0);
}

// A reflective surface's premultiplied color and its coverage at camera-relative `frag_pos` with outward `normal`:
// Schlick Fresnel from `f0` times what the reflected ray meets, plus the sun's glint, shadowed by `sun_shadow`, with
// `variance` the slope variance of the waves too fine to draw.
vec4 reflectiveColor(vec3 frag_pos, float frag_len, vec3 normal, float variance, float f0, float sun_shadow) {
    vec3 to_eye = -frag_pos / frag_len;
    float n_dot_v = max(dot(normal, to_eye), glint_min_view);
    float fresnel = f0 + (1.0 - f0) * pow(1.0 - n_dot_v, 5.0);
    // A reflection off a steep back slope points below the horizon; it sees the horizon's color.
    vec3 reflected = reflect(-to_eye, normal);
    // What the ray meets on screen, or the sky where it meets nothing: sky.frag's gradient, so it matches the sky pass.
    vec4 scene = sceneReflection(frag_pos, reflected);
    SkyParams sky_params = SkyParams(pc.globals.sky);
    vec3 sky = skyGradient(sky_params, vec3(reflected.x, max(reflected.y, 0.0), reflected.z)) * sky_params.exposure;
    vec3 reflection = mix(sky, scene.rgb, scene.a);

    vec3 to_sun = pc.sun.xyz;
    vec3 sun = sky_params.sun_color.rgb * (sky_params.sun_intensity * sky_params.sun_above_horizon * sky_params.exposure * sun_shadow);
    vec3 half_vector = normalize(to_sun + to_eye);
    float n_dot_h = max(dot(normal, half_vector), 1e-3);
    float n_dot_h2 = n_dot_h * n_dot_h;
    // The waves too fine to draw are no steeper than the drawn ones (waveNormal's `max_wave_slope`), or the far glint
    // spreads into a sheet.
    float roughness = glint_base_roughness + min(variance, 0.5 * max_wave_slope * max_wave_slope);
    float beckmann = exp((n_dot_h2 - 1.0) / (n_dot_h2 * roughness)) / (wave_pi * roughness * n_dot_h2 * n_dot_h2);
    // The frame is not tone mapped, so a hard cap clips every glinting pixel to flat white; the glint rolls off toward
    // `glint_max` instead, keeping its falloff.
    float raw_glint = beckmann * fresnel / (4.0 * n_dot_v);
    float glint = raw_glint / (1.0 + raw_glint / glint_max) * step(0.0, dot(normal, to_sun));

    // The surface is only a reflection: the light it does not reflect goes into the block, whose color the volume
    // term gives what shows through.
    return vec4(reflection * fresnel + sun * glint, fresnel);
}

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

    Material mat = pc.globals.materials.items[block_array_layer];
    // Absorption is position-independent so entry/exit cancel; the composite applies day/night to scatter.
    vec3 absorption = max(vec3(1.0) - mat.volume_color, vec3(absorption_floor));
    float optical_depth = clamp(dist_to_bg * mat.density * face_sign, -max_optical_depth, max_optical_depth);
    vec3 channel_optical_depth = optical_depth * absorption;

    float surface_revealage = 0.0;
    vec4 surface_accum = vec4(0.0);

    // World x and z from the camera's whole block, and how many blocks one pixel spans there: the waves read both. The
    // derivatives are taken here, in uniform control flow.
    vec2 wave_point = frag_pos.xz + eyeFraction(pc.globals.views[pc.view]).xz;
    float wave_footprint = max(length(dFdx(wave_point)), length(dFdy(wave_point)));

    // The unclamped reference keeps the surface term past sky_dist; the clamp serves only the volume integral.
    if (bg_depth_linear_raw >= fragment_depth && gl_FrontFacing) {
        // directionInwardNormal gives inward normals (see fragshader.frag), so Lambert uses -sun_dir.
        vec3 normal = directionInwardNormal(side);
        float sun_day = pc.sun.w;
        float ndl = max(dot(normal, -pc.sun.xyz), 0.0);
        float ambient = mix(ambient_min, ambient_max, sun_day);
        float direct = ndl * sun_day;
        float sun_shadow = 1.0;
        if (shadow_params.cascade_count != 0u) {
            // Shadowing applies to the surface term only; the volume absorption stays position-independent.
            if (shadow_params.debug_colors != 0u) {
                unlit_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
            } else if (direct > 0.0) {
                // direct is 0 at night or on an unlit face, so the shadow needs no taps.
                sun_shadow = sampleShadow(frag_pos, normal, ndl);
                direct *= sun_shadow;
            }
        }
        vec4 color = vec4((ambient + direct) * unlit_color.rgb, unlit_color.a);
        // A face without reflectance shows its texture at the texture's own alpha. A reflective material's surface is
        // only its Fresnel reflection instead, with the waves tilting its top faces.
        float view_alpha = color.a;
        if (mat.reflectance > 0.0 && debug_hash == 0u) {
            float variance = 0.0;
            vec3 surface_normal = side == up_direction && mat.waves > 0.0 ? waveNormal(wave_point, wave_footprint, mat.waves, variance) : -normal;
            vec4 reflective = reflectiveColor(frag_pos, frag_len, surface_normal, variance, mat.reflectance, sun_shadow);
            view_alpha = reflective.a;
            color = vec4(reflective.rgb / reflective.a, 1.0);
        }
        // Foam covers the surface where the scene lies close behind it, lit like a rough white face.
        if (mat.foam > 0.0 && !bg_is_sky && debug_hash == 0u) {
            float foam = foamDensity(wave_point, dist_to_bg, mat.foam);
            vec3 foam_color = foam_albedo * (ambient + direct);
            color.rgb = mix(color.rgb * view_alpha, foam_color, foam) / mix(view_alpha, 1.0, foam);
            view_alpha = mix(view_alpha, 1.0, foam);
        }
        // Caustics relight the bed below a waving top face: the surface adds the change to the bed's color as it
        // reaches the eye through the water.
        bool lit = sun_day > 0.0 && sun_shadow > 0.0;
        if (mat.caustics > 0.0 && mat.waves > 0.0 && side == up_direction && lit && !bg_is_sky && frag_len < caustic_reach && debug_hash == 0u) {
            vec3 bed = frag_pos * (bg_depth_linear_raw / fragment_depth);
            float light = mat.caustics * sun_shadow * causticLight(bed, frag_pos.y, mat.waves);
            vec3 bed_color = texelFetch(scene_color_texture, ivec2(gl_FragCoord.xy), 0).rgb * exp(-max(channel_optical_depth, 0.0));
            float alpha = max(view_alpha, 1e-3);
            color.rgb = max(color.rgb * alpha + bed_color * light, 0.0) / alpha;
        }

        float weight = view_alpha * max(min_weight, max_weight * gl_FragCoord.z * gl_FragCoord.z * gl_FragCoord.z);
        surface_accum = vec4(color.rgb * view_alpha, view_alpha) * weight;
        surface_revealage = view_alpha;
    }

    out_accum = vec4(channel_optical_depth, surface_revealage);
    out_reveal = surface_accum;
    out_volume = optical_depth;
}
