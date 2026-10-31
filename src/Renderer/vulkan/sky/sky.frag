#version 460 core

layout(location = 0) out vec4 out_color;
layout(location = 0) in vec2 out_ndc;

// std430 layout, mirrored exactly by SkyParams in SkyRenderer.zig. All vector members are
// vec4, because Zig would round a vec3-sized field to 16 bytes and GLSL std430 vec3 is 12.
// The camera block replaces an inverse view-projection matrix. The view is a pure rotation
// about the origin, so the view ray is just a combination of the camera basis vectors.
// The host sends sun_dir, moon_dir and planet_dirs unit-length, so this shader never
// normalizes them. The host also precomputes the trailing frame constants for the same
// reason.
layout(set = 0, binding = 0) readonly buffer SkyParamsBlock {
    vec4 camera_front;
    vec4 camera_side;
    vec4 camera_up;
    float tan_factor;
    float tan_half;
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sun_glow_color;
    float sun_angular_radius;
    float sun_glow_power;
    float sun_intensity;
    vec4 moon_dir;
    vec4 moon_color;
    float moon_angular_radius;
    float moon_phase;
    vec4 planet_dirs[4];
    vec4 planet_colors[4];
    float planet_radii[4];
    float planet_count;
    float star_density;
    float star_seed;
    float star_brightness_min;
    float star_brightness_max;
    vec4 zenith_color;
    vec4 horizon_color;
    vec4 ground_color;
    vec4 sun_scatter;
    float transition_power;
    float exposure;
    float sun_above_horizon;
    float moon_above_horizon;
    float day_factor;
    float moon_lit_bias;
    vec4 moon_sun_side;
} sky;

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

vec3 gradient(vec3 dir) {
    float h = dir.y;
    float h_up = clamp(h, 0.0, 1.0);
    vec3 day_col = mix(sky.horizon_color.xyz, sky.zenith_color.xyz, pow(h_up, 1.0 / max(sky.transition_power, 0.001)));
    day_col = mix(day_col, sky.ground_color.xyz, 1.0 - smoothstep(-0.2, 0.0, h));

    float sun_elev = sky.sun_dir.y;
    float twilight = 1.0 - smoothstep(0.02, 0.4, abs(sun_elev));

    // h_up^1.5 and the sun terms below are integer/half exponents: multiply them out
    // instead of paying for `pow`.
    vec3 night_col = mix(vec3(0.012, 0.016, 0.03), vec3(0.05, 0.08, 0.17), h_up * sqrt(h_up));
    night_col = mix(night_col, vec3(0.008, 0.008, 0.012), 1.0 - smoothstep(-0.1, 0.0, h));

    vec3 col = mix(night_col, day_col, sky.day_factor);

    // Scatter tint hugs the horizon when the sun is low (dusk/dawn).
    float sun_down = max(0.0, 1.0 - sun_elev);
    float sun_horizon = sun_down * sun_down;
    float sun_dot = max(dot(dir, sky.sun_dir.xyz), 0.0);
    float sun_dot2 = sun_dot * sun_dot;
    float halo = sun_dot2 * sun_dot2 * sun_dot2 * sun_dot2;
    col += sky.sun_scatter.xyz * sun_horizon * twilight * 0.45;
    col += sky.sun_glow_color.xyz * halo * sun_horizon * twilight * 0.35;
    return col;
}

void main() {
    vec3 dir = normalize(sky.camera_front.xyz + sky.camera_side.xyz * (out_ndc.x * sky.tan_factor) - sky.camera_up.xyz * (out_ndc.y * sky.tan_half));

    vec3 col = gradient(dir);
    if (sky.day_factor < 1.0) col += drawStars(dir) * (1.0 - sky.day_factor);
    col += drawSun(dir);
    col += drawMoon(dir);
    col += drawPlanets(dir);

    col *= sky.exposure;
    out_color = vec4(col, 1.0);
}
