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

vec3 drawSun(vec3 dir) {
    // The sun term is a product of a frame-constant horizon factor, so a below-horizon sun
    // contributes nothing: skip the disc and the (expensive) glow exponent for those pixels.
    float above_horizon = sky.sun_above_horizon;
    if (above_horizon <= 0.0) return vec3(0.0);
    float cos_a = dot(dir, sky.sun_dir.xyz);
    float ang = acos(clamp(cos_a, -1.0, 1.0));
    float disc = 1.0 - smoothstep(sky.sun_angular_radius * 0.9, sky.sun_angular_radius, ang);
    float glow = pow(max(cos_a, 0.0), max(sky.sun_glow_power, 1.0));
    return (sky.sun_color.xyz * disc + sky.sun_glow_color.xyz * glow) * sky.sun_intensity * above_horizon;
}

vec3 drawMoon(vec3 dir) {
    vec3 mdir = sky.moon_dir.xyz;
    float above_horizon = sky.moon_above_horizon;
    if (above_horizon <= 0.0) return vec3(0.0);
    float cos_a = clamp(dot(dir, mdir), -1.0, 1.0);
    // Off the disc the moon adds nothing, so skip the angle and the lighting.
    if (cos_a <= cos(sky.moon_angular_radius)) return vec3(0.0);
    float disc = 1.0 - smoothstep(sky.moon_angular_radius * 0.9, sky.moon_angular_radius, acos(cos_a));

    // The moon is antipodal to the sun, so its lit fraction and the sun direction seen across
    // its disc stay fixed for the frame. Only the pixel's offset on the disc varies.
    vec3 disc_offset = dir - mdir * cos_a;
    float offset_length = length(disc_offset);
    float facing = offset_length > 1e-6 ? dot(disc_offset / offset_length, sky.moon_sun_side.xyz) : 0.0;
    float lit = clamp(facing + sky.moon_lit_bias, 0.0, 1.0);
    return sky.moon_color.xyz * disc * lit * sky.moon_phase * above_horizon;
}

vec3 drawPlanets(vec3 dir) {
    vec3 col = vec3(0.0);
    int n = min(int(sky.planet_count), 4);
    for (int i = 0; i < n; i++) {
        vec3 pdir = sky.planet_dirs[i].xyz;
        // The planet contributes nothing below the horizon. The horizon factor stays fixed
        // for the frame, so this branch is uniform and only skips the disc test.
        float above_horizon = smoothstep(-0.01, 0.02, pdir.y);
        if (above_horizon <= 0.0) continue;
        float ang = acos(clamp(dot(dir, pdir), -1.0, 1.0));
        float disc = 1.0 - smoothstep(sky.planet_radii[i] * 0.9, sky.planet_radii[i], ang);
        float illum = clamp(dot(pdir, sky.sun_dir.xyz) * 0.5 + 0.5, 0.0, 1.0);
        col += sky.planet_colors[i].xyz * disc * (0.2 + 0.8 * illum) * above_horizon;
    }
    return col;
}


void main() {
    vec3 dir = normalize(sky.camera_front.xyz + sky.camera_side.xyz * (out_ndc.x * sky.tan_factor) - sky.camera_up.xyz * (out_ndc.y * sky.tan_half));

    vec3 col = skyGradient(sky, dir);
    if (sky.day_factor < 1.0) col += drawStars(dir) * (1.0 - sky.day_factor);
    col += drawSun(dir);
    col += drawMoon(dir);
    col += drawPlanets(dir);

    col *= sky.exposure;
    out_color = vec4(col, 1.0);
}
