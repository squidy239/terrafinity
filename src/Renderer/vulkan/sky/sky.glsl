#ifndef SKY_GLSL
#define SKY_GLSL

// The sky's per-frame params and gradient, shared by the sky pass and the reflections that show the sky.

#extension GL_EXT_buffer_reference : require

// The moon's RGBA8 texels, rows top first (`SkyRenderer.loadMoon`).
layout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer MoonTexels {
    uint texels[];
};

// std430 layout, mirrored exactly by SkyParams in SkyRenderer.zig. All vector members are
// vec4, because Zig would round a vec3-sized field to 16 bytes and GLSL std430 vec3 is 12.
// The camera block replaces an inverse view-projection, since the view is a pure rotation
// about the origin; the host sends unit-length directions and the frame constants.
layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer SkyParams {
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
    float sun_pixels;
    vec4 moon_dir;
    vec4 moon_color;
    float moon_angular_radius;
    float moon_phase;
    float ambient;
    float star_density;
    float star_seed;
    float star_brightness_min;
    float star_brightness_max;
    vec4 zenith_color;
    vec4 horizon_color;
    vec4 ground_color;
    vec4 sun_scatter;
    float transition_power;
    float day_factor;
    float sun_light;
    float moon_light;
    MoonTexels moon_texels;
    uint moon_size;
};

// Whether the shadow cascades serve the moon: its direct light is the brighter one (`SkyParams.shadowLight`).
bool moonShadows(SkyParams sky) {
    return sky.moon_light > sky.sun_light;
}

// How far a body in unit direction `dir` has risen above the horizon, as a ramp from 0 to 1.
float bodyAboveHorizon(vec3 dir) {
    return smoothstep(-0.01, 0.02, dir.y);
}

// The sky's color along unit `dir` without the sun, moon, and stars.
vec3 skyGradient(SkyParams sky, vec3 dir) {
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

#endif
