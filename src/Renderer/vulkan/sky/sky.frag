#version 460 core

layout(location = 0) out vec4 out_color;
layout(location = 0) in vec2 out_ndc;

#include "sky.glsl"

layout(push_constant) uniform SkyPush {
    SkyParams params;
} push;

// Every function below reads the frame's params straight from the push constant.
#define sky push.params

float hash11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

float hash13(vec3 p3) {
    p3 = fract(p3 * 0.1031);
    p3 += dot(p3, p3.zyx + 31.32);
    return fract((p3.x + p3.y) * p3.z);
}

vec3 starColor(float n) {
    float t = hash11(n);
    return mix(vec3(0.55, 0.65, 1.0), vec3(1.0, 0.85, 0.6), t);
}

vec3 drawStars(vec3 dir) {
    float density = max(sky.star_density, 1e-4);
    vec3 c = floor(dir * density);
    const float radius = 0.004;
    if (hash13(c + sky.star_seed) < 0.90) return vec3(0.0);
    vec3 jitter = vec3(hash13(c * 7.31), hash13(c * 13.7), hash13(c * 3.17));
    vec3 star_dir = normalize(c + jitter);
    float cos_a = clamp(dot(dir, star_dir), -1.0, 1.0);
    // Outside the disc the star adds nothing, so skip the angle and the color hashes.
    if (cos_a <= cos(radius)) return vec3(0.0);
    float disc = 1.0 - smoothstep(0.0, radius, acos(cos_a));
    float brightness = mix(sky.star_brightness_min, sky.star_brightness_max, hash13(c * 5.0));
    return starColor(hash13(c * 9.0)) * disc * disc * brightness;
}

// The axis the sun and moon orbit around (`computeSunDirection` moves them in the YZ plane). Both discs keep it as their
// right edge, so their textures stay upright relative to the orbit.
const vec3 orbit_axis = vec3(1.0, 0.0, 0.0);

// The ray's position on the plane facing the body in unit direction `body`: the sines of its offsets along `orbit_axis`
// and the disc's up, so right × up points at the viewer.
// The far hemisphere projects onto the same plane, so callers draw only rays toward the body.
vec2 discPlane(vec3 dir, vec3 body) {
    return vec2(dot(dir, orbit_axis), dot(dir, cross(orbit_axis, body)));
}

vec3 drawSun(vec3 dir) {
    // The sun term is a product of a frame-constant horizon factor, so a below-horizon sun
    // contributes nothing: skip the disc and the (expensive) glow exponent for those pixels.
    float above_horizon = bodyAboveHorizon(sky.sun_dir.xyz);
    if (above_horizon <= 0.0 || dot(dir, sky.sun_dir.xyz) <= 0.0) return vec3(0.0);
    // Every ray in a cell of a grid `sun_pixels` cells across the disc takes the cell center's disc and glow, so
    // both step in whole pixels. Offsetting by half the count puts the disc's edge on cell edges for odd counts too.
    float extent = sin(sky.sun_angular_radius);
    float pixels = max(round(sky.sun_pixels), 1.0);
    float cell = max(2.0 * extent / pixels, 1e-6);
    float half_count = 0.5 * pixels;
    vec2 center = (floor(discPlane(dir, sky.sun_dir.xyz) / cell + half_count) + 0.5 - half_count) * cell;
    float center_sin2 = dot(center, center);
    float disc = center_sin2 < extent * extent ? 1.0 : 0.0;
    // cos^power of the center's angle, with the cosine's square root folded into the exponent.
    float glow = pow(max(1.0 - center_sin2, 0.0), 0.5 * max(sky.sun_glow_power, 1.0));
    return (sky.sun_color.xyz * disc + sky.sun_glow_color.xyz * glow) * sky.sun_intensity * above_horizon;
}

// The direction the moon's light comes from in its disc frame (right, up, toward the viewer). A sphere lit from angle
// `a` off the viewer has a lit fraction of (1 + cos a) / 2, so the phase sets cos a. Lit from the right, a phase
// under one half is a crescent and over one half gibbous.
vec3 moonLightDirection() {
    float light_cos = 2.0 * clamp(sky.moon_phase, 0.0, 1.0) - 1.0;
    return vec3(sqrt(1.0 - light_cos * light_cos), 0.0, light_cos);
}

// The moon's color and coverage. Every ray in a texel takes that texel's color and the lighting at the texel
// center's point on the sphere, so the phase's terminator steps along texel edges.
vec4 drawMoon(vec3 dir) {
    float above_horizon = bodyAboveHorizon(sky.moon_dir.xyz);
    if (above_horizon <= 0.0 || dot(dir, sky.moon_dir.xyz) <= 0.0) return vec4(0.0);
    // The texture's square spans the disc, in units of its radius with y down like the texture's rows.
    vec2 square = discPlane(dir, sky.moon_dir.xyz) * vec2(1.0, -1.0) / max(sin(sky.moon_angular_radius), 1e-6);
    if (max(abs(square.x), abs(square.y)) >= 1.0) return vec4(0.0);
    uint size = sky.moon_size;
    uvec2 texel = min(uvec2((square * 0.5 + 0.5) * float(size)), uvec2(size - 1u));
    vec4 color = unpackUnorm4x8(sky.moon_texels.texels[texel.y * size + texel.x]);

    // The sphere point under the texel center, in the disc frame (right, up, toward the viewer).
    vec2 center = ((vec2(texel) + 0.5) / float(size) * 2.0 - 1.0) * vec2(1.0, -1.0);
    vec3 normal = vec3(center, sqrt(max(1.0 - dot(center, center), 0.0)));
    float lit = dot(normal, moonLightDirection()) > 0.0 ? 1.0 : 0.0;
    float coverage = color.a * above_horizon;
    return vec4(color.rgb * sky.moon_color.xyz * lit * coverage, coverage);
}

void main() {
    vec3 dir = normalize(sky.camera_front.xyz + sky.camera_side.xyz * (out_ndc.x * sky.tan_factor) - sky.camera_up.xyz * (out_ndc.y * sky.tan_half));

    vec3 col = skyGradient(sky, dir);
    // The moon's dark side still hides the stars behind it.
    vec4 moon = drawMoon(dir);
    if (sky.day_factor < 1.0) col += drawStars(dir) * (1.0 - sky.day_factor) * (1.0 - moon.a);
    col += drawSun(dir);
    col += moon.rgb;

    out_color = vec4(col, 1.0);
}
