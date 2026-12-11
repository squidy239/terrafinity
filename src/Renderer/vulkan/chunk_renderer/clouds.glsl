#ifndef CLOUDS_GLSL
#define CLOUDS_GLSL

// Voxel clouds (clouds.comp, clouds.task, clouds.mesh): cubes of the render-only cloud block in one altitude band.
// A cloud column's cubes run up from the band's base to the height the noise gives its world x and z
// (cloudThickness), and down below it by `bottom_extension` of that height. So a level is a square of columns, each
// one run of cubes, and the clouds' surface is each column's top and bottom plus, per column edge, one wall between
// the two columns' tops and one between their bottoms. Like the grass, the levels of detail split the distance from `lod_near_radius` out to the radius, and each level farther out has one
// subdivision fewer (clouds.zig `placeLevels`). A level holds no columns inside the next finer level's square, and
// every level's cubes start at the band's base, so across a level's border its columns meet the coarser level's.

#include "meshlet.glsl"

// The heightfield lattice: every level's slice in turn, each point holding the 3D noise (x, z and time) at the
// current time, row by row along x, then z.
layout(buffer_reference, std430, buffer_reference_align = 4) buffer CloudLatticeBuffer {
    float points[];
};

// 3D gradient noise stays roughly within +-0.8, so this scale spreads it over the full [0, 1].
const float cloud_noise_spread = 0.65;
// Below this sun height the clouds cast no shadow: the ray toward the sun runs too far through the band.
const float cloud_shadow_min_elevation = 0.02;
// The height of a column inside the next finer level's square, which this level does not draw.
const float cloud_not_drawn = -1.0;

// A tile's columns plus the row and column before them, whose heights the tile's low-edge walls reach.
const uint cloud_tile_apron = cloud_tile_columns + 1u;

// Task to mesh: the tile's level, its first column, and each apron column's cloud height above the base
// (cloudColumnHeight), row by row from the column before the first.
struct CloudTilePayload {
    uint level;
    ivec2 first;
    float heights[cloud_tile_apron * cloud_tile_apron];
};

// The index of workgroup `id` (gl_WorkGroupID) in a dispatch spread over rows of cloud_dispatch_row workgroups. It
// takes the id because the fragment stages, which include this file, have none.
uint cloudWorkgroupIndex(uvec3 id) {
    return id.y * cloud_dispatch_row + id.x;
}

float cloudLatticePoint(CloudLevel cloud_level, ivec2 point) {
    CloudLatticeBuffer lattice = CloudLatticeBuffer(pc.globals.clouds.lattice);
    return lattice.points[cloud_level.first_point + uint(point.y) * cloud_level.lattice_size.x + uint(point.x)];
}

// How tall the cloud stands above the band's base at `eye_relative` (world x and z in blocks from the camera's whole
// block), from `level`'s lattice: the noise interpolated bilinearly between lattice points, with the share the
// coverage leaves open cut off, scaled to the band's height.
float cloudThickness(uint level, vec2 eye_relative) {
    float coverage = pc.globals.clouds.coverage;
    if (coverage <= 0.0) return 0.0;
    CloudLevel cloud_level = pc.globals.clouds.levels[level];
    vec2 size = vec2(cloud_level.lattice_size);
    vec2 p = clamp(cloud_level.lattice_shift + eye_relative / cloud_level.lattice_spacing, vec2(0.0), size - 1.001);
    ivec2 low = ivec2(p);
    vec2 f = p - vec2(low);
    float value = mix(mix(cloudLatticePoint(cloud_level, low), cloudLatticePoint(cloud_level, low + ivec2(1, 0)), f.x),
        mix(cloudLatticePoint(cloud_level, low + ivec2(0, 1)), cloudLatticePoint(cloud_level, low + ivec2(1, 1)), f.x), f.y);
    float noise = clamp(0.5 + cloud_noise_spread * value, 0.0, 1.0);
    return max(noise - (1.0 - coverage), 0.0) / coverage * pc.globals.clouds.height;
}

// The level holding draw tile `tile`, which is below `tile_count`.
uint cloudTileLevel(uint tile) {
    uint level = 0u;
    while (level + 1u < pc.globals.clouds.level_count && pc.globals.clouds.levels[level + 1u].first_tile <= tile) level++;
    return level;
}

// Tiles per side of a level with `columns` columns per side. They reach one column past the last, so that column
// owns the walls on the level's high edges. Must equal clouds.zig `tilesAcross`.
uint cloudTilesAcross(uint columns) {
    return columns / cloud_tile_columns + 1u;
}

// The first column of `level`'s draw tile `tile`.
ivec2 cloudTileColumn(uint level, uint tile) {
    uint across = cloudTilesAcross(pc.globals.clouds.levels[level].columns);
    uint local = tile - pc.globals.clouds.levels[level].first_tile;
    return ivec2(local % across, local / across) * int(cloud_tile_columns);
}

bool cloudColumnInLevel(uint level, ivec2 column) {
    return all(greaterThanEqual(column, ivec2(0))) && all(lessThan(column, ivec2(pc.globals.clouds.levels[level].columns)));
}

// `level`'s column `column`, which lies in the level: the cloud's height above the base in whole cubes, rounded up so
// any cloud at the column's center fills a cube. Rounding to the nearest cube emptied every column under half a cube
// thick, which opened square shafts along cloud borders. A column past the radius holds none.
float cloudOwnHeight(uint level, ivec2 column) {
    CloudLevel cloud_level = pc.globals.clouds.levels[level];
    vec2 center = cloud_level.low.xz + (vec2(column) + 0.5) * cloud_level.scale;
    if (length(center) > pc.globals.clouds.radius) return 0.0;
    return ceil(cloudThickness(level, center) / cloud_level.scale) * cloud_level.scale;
}

// The cloud's height above the base at `level`'s column `column`. Past the level's edge it is the next coarser
// level's column there, so a border wall reaches exactly the cloud beside it; inside the next finer level's square
// it is cloud_not_drawn.
float cloudColumnHeight(uint level, ivec2 column) {
    CloudLevel cloud_level = pc.globals.clouds.levels[level];
    if (!cloudColumnInLevel(level, column)) {
        if (level + 1u >= pc.globals.clouds.level_count) return 0.0;
        CloudLevel coarser = pc.globals.clouds.levels[level + 1u];
        vec2 center = cloud_level.low.xz + (vec2(column) + 0.5) * cloud_level.scale;
        ivec2 outer = ivec2(floor((center - coarser.low.xz) / coarser.scale));
        return cloudColumnInLevel(level + 1u, outer) ? cloudOwnHeight(level + 1u, outer) : 0.0;
    }
    if (level > 0u) {
        // The CPU puts every level's square on its coarser neighbor's cubes, so a column's low corner decides.
        CloudLevel finer = pc.globals.clouds.levels[level - 1u];
        vec2 low = cloud_level.low.xz + vec2(column) * cloud_level.scale;
        vec2 finer_high = finer.low.xz + float(finer.columns) * finer.scale;
        if (all(greaterThanEqual(low, finer.low.xz)) && all(lessThan(low, finer_high))) return cloud_not_drawn;
    }
    return cloudOwnHeight(level, column);
}

// Whether the camera sits in a cloud cube, by the column rule at its column in the nearest level, which always holds
// the camera (clouds.zig `placeLevels`), and how far above the camera that column's cloud ends.
bool cloudHoldsCamera(out float above) {
    vec3 eye = eyeFraction(pc.globals.views[pc.view]);
    CloudLevel nearest = pc.globals.clouds.levels[0];
    float height = cloudOwnHeight(0u, ivec2(floor((eye.xz - nearest.low.xz) / nearest.scale)));
    float top = nearest.low.y + height;
    above = top - eye.y;
    return eye.y >= nearest.low.y - height * pc.globals.clouds.bottom_extension && eye.y < top;
}

// The finest level whose square holds `eye_relative` (world x and z), or level_count when none does.
uint cloudLevelAt(vec2 eye_relative) {
    for (uint level = 0u; level < pc.globals.clouds.level_count; level++) {
        CloudLevel cloud_level = pc.globals.clouds.levels[level];
        if (cloudColumnInLevel(level, ivec2(floor((eye_relative - cloud_level.low.xz) / cloud_level.scale)))) return level;
    }
    return pc.globals.clouds.level_count;
}

// The blocks of cloud above height `y` (from the camera's whole block) in the column at `crossing` (world x and z from
// that block): from `y` up to the column's top, but never more than the column holds, so the air under a cloud does
// not count. None where no level holds the crossing or past the radius.
float cloudAbove(vec2 crossing, float y) {
    uint level = cloudLevelAt(crossing);
    if (level == pc.globals.clouds.level_count || length(crossing) > pc.globals.clouds.radius) return 0.0;
    float height = cloudThickness(level, crossing);
    return clamp(pc.globals.clouds.base + height - y, 0.0, height * (1.0 + pc.globals.clouds.bottom_extension));
}

// The share of direct light from unit `to_light` (toward the sun or the moon) that reaches camera-relative
// `frag_pos` through the cloud above it, in the column where the ray toward the light crosses the band's base.
float cloudDirectLight(vec3 to_light, vec3 frag_pos, vec3 eye_fraction) {
    float extinction = pc.globals.clouds.shadow_extinction;
    if (pc.globals.clouds.level_count == 0u || extinction <= 0.0 || to_light.y <= cloud_shadow_min_elevation) return 1.0;
    float y = eye_fraction.y + frag_pos.y;
    vec2 crossing = frag_pos.xz + eye_fraction.xz + to_light.xz * (max(pc.globals.clouds.base - y, 0.0) / to_light.y);
    // The transmission setting blends the shadowed share toward fully lit: that fraction always gets through.
    return mix(exp(-cloudAbove(crossing, y) / to_light.y * extinction), 1.0, pc.globals.clouds.light_transmission);
}

// Direct light remaining at camera-relative `frag_pos`, from its depth below the cloud top. Cloud faces integrate this
// over the view ray, so only lower parts of the volume darken.
float cloudBottomLight(vec3 frag_pos, vec3 eye_fraction) {
    return exp(-cloudAbove(frag_pos.xz + eye_fraction.xz, eye_fraction.y + frag_pos.y) * pc.globals.clouds.bottom_darkness);
}

#endif
