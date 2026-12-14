#version 460 core
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_mesh_shader : require

#include "meshlet.glsl"
#include "shadow.glsl"
#include "sky.glsl"
#include "water.glsl"
#include "clouds.glsl"

// The pass depth-tests against the opaque depth with no depth write and never discards,
// so the early test only skips the body for fragments opaque geometry already hides.
// The volume's exit faces are dropped by that same test either way.
layout(early_fragment_tests) in;

layout(location = 0) out vec4 out_accum;
layout(location = 1) out vec4 out_reveal;
layout(location = 2) out vec2 out_volume;

layout(location = 2) perprimitiveEXT flat in uint face_info;
layout(set = 0, binding = 0) uniform sampler2D textures[];
layout(set = 1, binding = 0) uniform sampler2D opaque_depth_texture;
// The opaque scene and sky, which reflective surfaces reflect (sceneReflection).
layout(set = 1, binding = 4) uniform sampler2D scene_color_texture;

// WBOIT bounds: max_weight scales the z^3 falloff, min_weight floors far fragments above zero.
const float max_weight = 3000.0;
const float min_weight = 1e-2;

// The reflection march: its first step in blocks, each step's growth, its step count (so it reaches about 300
// blocks), the bisection steps that refine a hit, how far past a surface, in steps, a ray still counts as hitting it,
// and the share of the screen at its edges over which reflections fade out.
const float reflection_first_step = 0.25;
const float reflection_step_growth = 1.18;
const uint reflection_steps = 32u;
const uint reflection_refine_steps = 4u;
const float reflection_thickness = 2.0;
const float reflection_edge_fade = 0.08;
// The widest a blurred reflection hit spreads its taps, in pixels.
const float reflection_max_blur_pixels = 24.0;
// The glint's roughness (Beckmann slope variance) where every wave resolves, its strength cap, and a floor on the view
// cosine that keeps grazing glints finite.
const float glint_base_roughness = 0.004;
const float glint_max = 0.8;
const float glint_min_view = 0.05;
// The peak of the sun seen through a surface from inside its medium, before it rolls off toward `glint_max`.
const float window_sun_gain = 4.0;
// Seen from inside a medium, a surface reflecting less than this skips the march for what it mirrors and shows the
// medium's own scattered light instead.
const float inside_reflection_min = 0.05;

// The opaque scene's color where a ray from camera-relative `origin` along unit `direction` first passes behind it,
// in rgb, with how much to trust it in a: none for a ray that leaves the screen, reaches the sky, or runs out of steps,
// fading near the screen's edge and toward the march's end, so the sky reflection takes over smoothly. `distance` is
// how far the ray ran to the hit. A hit blurs over the width `spread` radians of rays would cover there.
vec4 sceneReflection(vec3 origin, vec3 direction, float spread, out float distance) {
    distance = 0.0;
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
            distance = length(high - origin);
            vec2 edge = min(uv, 1.0 - uv) / reflection_edge_fade;
            float trust = clamp(min(edge.x, edge.y), 0.0, 1.0) * (1.0 - float(step) / float(reflection_steps));
            // ray_x holds blocks per pixel per unit clip w, so this turns the blur's width at the hit into pixels.
            float hit_w = (view.projview * vec4(high, 1.0)).w;
            float radius = min(spread * distance / (length(view.ray_x.xyz) * hit_w), reflection_max_blur_pixels);
            vec2 center = clamp(uv, 0.0, 1.0) * size;
            vec3 color = 0.5 * texelFetch(scene_color_texture, ivec2(center), 0).rgb;
            for (int tap = 0; tap < 4; tap++) {
                vec2 offset = radius * vec2(tap == 0 ? 1.0 : tap == 1 ? -1.0 : 0.0, tap == 2 ? 1.0 : tap == 3 ? -1.0 : 0.0);
                color += 0.125 * texelFetch(scene_color_texture, ivec2(clamp(center + offset, vec2(0.0), size - 1.0)), 0).rgb;
            }
            return vec4(color, trust);
        }
        previous = point;
        step_length *= reflection_step_growth;
    }
    return vec4(0.0);
}

// The share of the light from unit `to_light` (the sun or the moon) that reaches a face at camera-relative `frag_pos`
// with inward `normal`: none on a face without a surface, turned away, or while that light is off, else the cascades'
// shadow when they serve that light, dimmed by the clouds. The cascade debug view tints instead of shadowing.
float lightShadow(vec3 to_light, float strength, bool served, bool has_surface, vec3 frag_pos, vec3 normal) {
    float ndl = dot(normal, -to_light);
    if (strength <= 0.0 || ndl <= 0.0 || !has_surface) return 0.0;
    float shadow = served && shadow_params.debug_colors == 0u ? sampleShadow(frag_pos, normal, ndl) : 1.0;
    return shadow * cloudDirectLight(to_light, frag_pos, eyeFraction(pc.globals.views[pc.view]));
}

// `variance`, the slope variance of the waves too fine to draw, capped: those waves are no steeper than the drawn ones
// (waveNormal's `max_wave_slope`), or the far glint spreads into a sheet.
float fineWaveVariance(float variance) {
    return min(variance, 0.5 * max_wave_slope * max_wave_slope);
}

// The roughness a glint takes from the waves too fine to draw.
float glintRoughness(float variance) {
    return glint_base_roughness + fineWaveVariance(variance);
}

// How far, in radians, the waves too fine to draw scatter a reflection: twice their slope spread, since a reflection
// turns twice as far as the surface tilts. It blurs the far sea's reflection instead of leaving a perfect mirror.
float reflectionSpread(float variance) {
    return 2.0 * sqrt(fineWaveVariance(variance));
}

// The sky seen along `direction`, blurred vertically by `spread` radians: its gradient runs up and down, so three
// samples along that axis cover the blur.
vec3 blurredSky(SkyParams sky_params, vec3 direction, float spread) {
    vec3 color = vec3(0.0);
    for (int tap = -1; tap <= 1; tap++) {
        vec3 tilted = normalize(direction + vec3(0.0, float(tap) * spread, 0.0));
        color += (tap == 0 ? 0.5 : 0.25) * skyGradient(sky_params, vec3(tilted.x, max(tilted.y, 0.0), tilted.z));
    }
    return color;
}

// The frame is not tone mapped, so a hard cap clips every glinting pixel to flat white; a glint rolls off toward
// `glint_max` instead, keeping its falloff.
float rollOffGlint(float raw_glint) {
    return raw_glint / (1.0 + raw_glint / glint_max);
}

// Schlick's Fresnel reflectance from `f0`, at `cosine` between the ray on the thinner side and the normal.
float schlick(float f0, float cosine) {
    return f0 + (1.0 - f0) * pow(1.0 - max(cosine, 0.0), 5.0);
}

// What a ray from camera-relative `origin` along unit `direction` meets, blurred over `spread` radians: the opaque
// scene where the march hits it, and elsewhere the sky (sky.frag's gradient, so it matches the sky pass). A ray inside
// the camera's medium sees that medium's glow instead of the sky, which also fogs a hit over the distance to it.
vec3 rayColor(vec3 origin, vec3 direction, float spread, bool in_eye_medium) {
    float distance;
    vec4 scene = sceneReflection(origin, direction, spread, distance);
    if (in_eye_medium) return mix(eyeMediumGlow(direction), throughEyeMedium(scene.rgb, distance, direction), scene.a);
    return mix(blurredSky(SkyParams(pc.globals.sky), direction, spread), scene.rgb, scene.a);
}

// The Beckmann glint of unit `to_light` (toward the sun or the moon) off outward `normal`, rolled off.
float directGlint(vec3 to_light, vec3 to_eye, vec3 normal, float roughness, float fresnel, float n_dot_v) {
    if (dot(normal, to_light) <= 0.0) return 0.0;
    float n_dot_h = max(dot(normal, normalize(to_light + to_eye)), 1e-3);
    float n_dot_h2 = n_dot_h * n_dot_h;
    float beckmann = exp((n_dot_h2 - 1.0) / (n_dot_h2 * roughness)) / (wave_pi * roughness * n_dot_h2 * n_dot_h2);
    return rollOffGlint(beckmann * fresnel / (4.0 * n_dot_v));
}

// A reflective surface's premultiplied color and its coverage at camera-relative `frag_pos` with outward `normal`:
// Schlick Fresnel from `f0` times what the reflected ray meets, plus the glints of the shadowed direct `sun` and `moon`
// light, with `variance` the slope variance of the waves too fine to draw.
vec4 reflectiveColor(vec3 frag_pos, float frag_len, vec3 normal, float variance, float f0, float sun, float moon) {
    vec3 to_eye = -frag_pos / frag_len;
    float n_dot_v = max(dot(normal, to_eye), glint_min_view);
    float fresnel = schlick(f0, n_dot_v);
    // A reflection off a steep back slope points below the horizon; it sees the horizon's color.
    vec3 reflection = rayColor(frag_pos, reflect(-to_eye, normal), reflectionSpread(variance), false);
    float roughness = glintRoughness(variance);

    // The surface is only a reflection: the light it does not reflect goes into the block, whose color the volume
    // term gives what shows through.
    float glint = sun * directGlint(pc.sun.xyz, to_eye, normal, roughness, fresnel, n_dot_v) +
        moon * directGlint(SkyParams(pc.globals.sky).moon_dir.xyz, to_eye, normal, roughness, fresnel, n_dot_v);
    return vec4(reflection * fresnel + glint, fresnel);
}

// What the surface of the camera's medium shows from inside it at camera-relative `frag_pos`, with `normal` facing the
// camera. The scene beyond comes through bent by the medium's refraction index, so the whole sky above squeezes into a
// circle (Snell's window). Past the critical angle the surface mirrors the inside, where a ray that meets nothing sees
// the medium's own scattered light. `variance` is the slope variance of the waves too fine to draw, and `sun` and
// `moon` the shadowed direct light.
vec3 insideSurfaceColor(vec3 frag_pos, float frag_len, vec3 normal, float variance, float sun, float moon) {
    Material mat = eyeMedium();
    vec3 view_dir = frag_pos / frag_len;
    vec3 inside_ray = reflect(view_dir, normal);
    float spread = reflectionSpread(variance);
    // refract returns zero past the critical angle, where the surface mirrors everything.
    vec3 outside_ray = refract(view_dir, normal, max(mat.refraction_index, 1.0));
    bool crosses = dot(outside_ray, outside_ray) > 0.0;
    // From the denser side, Schlick's approximation takes the angle on the thinner side.
    float fresnel = crosses ? schlick(mat.reflectance, -dot(outside_ray, normal)) : 1.0;
    vec3 inside = fresnel > inside_reflection_min ? rayColor(frag_pos, inside_ray, spread, true) : eyeMediumGlow(inside_ray);
    if (!crosses) return inside;
    // The sun and moon seen through the surface: lobes around them, widened by the waves too fine to draw.
    float roughness = glintRoughness(variance);
    sun *= rollOffGlint(window_sun_gain * exp((dot(outside_ray, pc.sun.xyz) - 1.0) / roughness));
    moon *= rollOffGlint(window_sun_gain * exp((dot(outside_ray, SkyParams(pc.globals.sky).moon_dir.xyz) - 1.0) / roughness));
    vec3 outside = rayColor(frag_pos, outside_ray, spread, false) + sun + moon;
    return mix(outside, inside, fresnel);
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
    vec3 bed = opaquePoint(frag_pos * gl_FragCoord.w, bg_depth_raw);

    // Eye-Z depths scaled by the ray slant; 1 / fragment_depth is the already-bound gl_FragCoord.w.
    float frag_len = length(frag_pos);
    Material mat = pc.globals.materials.items[block_array_layer];
    bool top_entry = gl_FrontFacing && side == up_direction && !bg_is_sky;
    float optical_depth = faceOpticalDepth(mat, bg_depth_raw, fragment_depth, frag_len * gl_FragCoord.w, gl_FrontFacing, side == up_direction, bed, frag_pos.y);
    // Absorption is position-independent so entry/exit cancel; the composite applies day/night to scatter.
    vec3 channel_optical_depth = optical_depth * mediumAbsorption(mat);

    // World x and z from the camera's whole block, and how many blocks one pixel spans there: the waves read both. The
    // derivatives are taken here, in uniform control flow. The footprint is the geometric mean of the pixel's two
    // sides: at a shallow angle one side stretches by 1 / sin of the angle, and taking it alone faded the waves within
    // a few dozen blocks of a camera standing at the shore.
    vec3 wave_point = frag_pos + eyeFraction(pc.globals.views[pc.view]);
    float wave_footprint = sqrt(length(dFdx(wave_point)) * length(dFdy(wave_point)));

    // directionInwardNormal gives inward normals (see fragshader.frag), so Lambert uses -sun_dir.
    vec3 normal = directionInwardNormal(side);
    // Shadowing applies to the surface terms only; the volume absorption stays position-independent. A face of a
    // material with no surface (a clear texture and no reflection or caustics, like a cloud) adds only its volume, so
    // it takes no shadow taps. Sun and moon light a face alike; the cascades serve the brighter one.
    bool has_surface = unlit_color.a > 0.0 || mat.reflectance > 0.0 || mat.caustics > 0.0;
    SkyParams sky_params = SkyParams(pc.globals.sky);
    // Only a front face and an exit face of the camera's own reflective medium read the light below, so every other
    // back face skips its shadow taps.
    bool lit_face = gl_FrontFacing || (mat.reflectance > 0.0 && cameraMedium().material == block_array_layer);
    float sun_shadow = lit_face ? lightShadow(pc.sun.xyz, sky_params.sun_light, !moonShadows(sky_params), has_surface, frag_pos, normal) : 0.0;
    float moon_shadow = lit_face ? lightShadow(sky_params.moon_dir.xyz, sky_params.moon_light, moonShadows(sky_params), has_surface, frag_pos, normal) : 0.0;
    float sun = sky_params.sun_light * sun_shadow;
    float moon = sky_params.moon_light * moon_shadow;
    if (shadow_params.cascade_count != 0u && shadow_params.debug_colors != 0u) unlit_color.rgb *= cascadeDebugColor(shadowCascadeIndex(frag_pos));
    vec4 color = vec4(0.0);
    float view_alpha = 0.0;
    // The unclamped reference keeps the surface term past sky_dist; the clamp serves only the volume integral.
    bool visible = bg_depth_linear_raw >= fragment_depth;
    if (visible && gl_FrontFacing) {
        // Ambient plus the sun's and moon's direct terms, as in fragshader.frag; a reflective face replaces this
        // color below.
        float lit = sky_params.ambient + max(dot(normal, -pc.sun.xyz), 0.0) * sun + max(dot(normal, -sky_params.moon_dir.xyz), 0.0) * moon;
        color = vec4(lit * unlit_color.rgb, unlit_color.a);
        // A face without reflectance shows its texture at the texture's own alpha. A reflective material's surface is
        // only its Fresnel reflection instead, with the waves tilting every face.
        view_alpha = color.a;
        if (mat.reflectance > 0.0 && debug_hash == 0u) {
            float variance = 0.0;
            vec3 surface_normal = mat.waves > 0.0 ? faceWaveNormal(side, wave_point, wave_footprint, mat.waves, variance) : -normal;
            vec4 reflective = reflectiveColor(frag_pos, frag_len, surface_normal, variance, mat.reflectance, sun, moon);
            view_alpha = reflective.a;
            color = vec4(reflective.rgb / reflective.a, 1.0);
        }
        // Caustics relight the bed below a waving top face: the surface adds the change to the bed's color as it
        // reaches the eye through the water.
        if (top_entry && sun_shadow > 0.0 && causticsReach(mat, bed, frag_pos.y)) {
            float light = sun_shadow * causticLight(bed, frag_pos.y, mat);
            vec3 bed_color = texelFetch(scene_color_texture, ivec2(gl_FragCoord.xy), 0).rgb * exp(-max(channel_optical_depth, 0.0));
            float alpha = max(view_alpha, 1e-3);
            color.rgb = max(color.rgb * alpha + bed_color * light, 0.0) / alpha;
        }
    } else if (visible && cameraMedium().material == block_array_layer && mat.reflectance > 0.0 && debug_hash == 0u) {
        // The camera's medium seen from inside: an exit face. Its surface hides what lies behind it, since it shows
        // the scene beyond bent and what it mirrors, so the volume term behind it never shows.
        float variance = 0.0;
        // The inward normal faces the camera inside the block; a wave normal points out of the face.
        vec3 surface_normal = mat.waves > 0.0 ? -faceWaveNormal(side, wave_point, wave_footprint, mat.waves, variance) : normal;
        color = vec4(insideSurfaceColor(frag_pos, frag_len, surface_normal, variance, sun, moon), 1.0);
        view_alpha = 1.0;
    }

    float surface_revealage = 0.0;
    vec4 surface_accum = vec4(0.0);
    if (view_alpha > 0.0) {
        // The camera's medium between the camera and the surface absorbs and scatters its light. The composite does the
        // same for the background, which it lays the surfaces over.
        if (eyeInMedium()) color.rgb = throughEyeMedium(color.rgb, frag_len, frag_pos / frag_len);
        float weight = view_alpha * max(min_weight, max_weight * gl_FragCoord.z * gl_FragCoord.z * gl_FragCoord.z);
        surface_accum = vec4(color.rgb * view_alpha, view_alpha) * weight;
        surface_revealage = view_alpha;
    }

    out_accum = vec4(channel_optical_depth, surface_revealage);
    out_reveal = surface_accum;
    out_volume = vec2(optical_depth, 0.0);
}
