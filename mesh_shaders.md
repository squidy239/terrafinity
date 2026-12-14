# Mesh renderer strategy (mesh-only)

Mesh-only: one task+mesh pipeline, no vertex fallback; drops Apple/MoltenVK until mesh-shader support lands there.

Shipped: a 2D greedy mesher with directional meshlets (32-bit faces, per-meshlet u16 palette); the task/mesh pipeline with per-instance and per-meshlet frustum, facing, and two-phase Hi-Z culling; and cached shadow tiles. See AGENTS.md "Mesh-shader chunk pipeline" (its "Shadow tiles" entry). Open below: dynamic voxel content (entities, grass, waves, rotating items) and the remaining VRAM ideas. The research notes describe the old u64-face vertex pipeline where they say so.

## Open follow-ups (shipped pipeline, profiler-gated)

1. Front-to-back instance order in the early pass, so the Hi-Z pyramid rejects more in the late pass.
2. Small-quad caps in mid and far shadow tiles: skip meshlets under a texel in light space.
3. Pipeline statistics (TASK/MESH_SHADER_INVOCATIONS, MESH_PRIMITIVES_GENERATED) on NV and AMD; task tuning is vendor-sensitive.
4. Dynamic voxel content through the same meshlet format: see `Dynamic voxel art` below.
5. Dynamic shadows: never dirty a cached tile for a moving object (one far tile spans hundreds of blocks); render movers per frame into a separate dynamic layer and multiply it with the cached cascades in shadow.glsl.

Links: https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_mesh_shader.html, https://www.khronos.org/blog/mesh-shading-for-vulkan, https://docs.vulkan.org/samples/latest/samples/extensions/mesh_shader_culling/README.html, https://developer.nvidia.com/blog/introduction-turing-mesh-shaders/, https://developer.nvidia.com/blog/using-mesh-shaders-for-professional-graphics/, https://github.com/nvpro-samples/gl_vk_meshlet_cadscene, https://github.com/MCRcortex/nvidium, https://modrinth.com/mod/meshelium, https://zeux.io/2023/01/16/meshlet-size-tradeoffs/, https://themaister.net/blog/2024/01/17/modernizing-granites-mesh-rendering/, https://vkguide.dev/docs/gpudriven/gpu_driven_engines/, https://nickmcd.me/2021/04/04/high-performance-voxel-engine/, https://www.supergoodcode.com/mesh-shaders-in-the-current-year/, https://github.com/zeux/meshoptimizer, https://media.contentapi.ea.com/content/dam/eacom/frostbite/files/chapter5-andersson-terrain-rendering-in-frostbite.pdf, https://www.tmarrec.dev/posts/mesh-shaders-and-meshlet-culling.html

## VRAM reduction (research; packed faces already ship)

- Faces first: 16-bit local-quantized bodies plus one per-meshlet header (block_type + side) cut 8 B/face to 2-4 B, lossless and CPU regroup only; meshopt codecs on the body stream after that (clustering buys nothing for quad instances).
- Textures: compress content (Basis -> BC7/ASTC) inside the existing bindless layout; reject atlas/array until descriptor pressure binds.
- Residency: keep the software tiers (cache + LOD + RocksDB spill); add indirect compaction so evicted slots cost no GPU work; defer VK sparse images.

Links: https://github.com/zeux/meshoptimizer, https://meshoptimizer.org/, https://github.com/zeux/meshoptimizer/blob/master/README.md, https://zeux.io/2023/01/16/meshlet-size-tradeoffs/, https://zeux.io/2024/04/09/meshlet-triangle-locality/, https://gpuopen.com/learn/mesh_shaders/mesh_shaders-meshlet_compression/, https://docs.vulkan.org/samples/latest/samples/extensions/descriptor_indexing/README.html, https://www.reddit.com/r/vulkan/comments/1qn3yqy/are_texture_atlases_required_in_2026/, https://ktx.io/, https://github.com/BinomialLLC/basis_universal, https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_mesh_shader.html, https://vkguide.dev/docs/gpudriven/gpu_driven_engines/, https://developer.nvidia.com/blog/using-mesh-shaders-for-professional-graphics/

## Waves, clouds, dynamic voxels (research)

- Waves: normal-scroll first (~zero risk), then Gerstner vertex displacement (water-only branch, pad water-chunk AABBs by max amplitude); sparse re-mesh only for gameplay changes at tick rate; FFT ocean only when open oceans demand it.
- Clouds: scrolling shell plus weather map first; Nubis-style raymarch only when fly-through matters; reject voxel-cloud drift-by-rewrite (churns the ring for no win over scrolling).
- All dynamics are pure f(seed/vectors, GameTime); per-frame animation must never allocate staging, remesh, or touch candidates.

Links: https://developer.nvidia.com/gpugems/gpugems/part-i-natural-effects/chapter-1-effective-water-simulation-physical-models, https://developer.nvidia.com/gpugems/gpugems2/part-ii-shading-lighting-and-shadows/chapter-18-using-vertex-texture-displacement, https://www.ubisoft.com/en-us/studio/laforge/news/5WHMK3tLGMGsqhxmWls1Jw/making-waves-in-ocean-surface-rendering-using-tiling-and-blending, https://www.researchgate.net/publication/326906476_The_technical_art_of_sea_of_thieves, https://www.guerrilla-games.com/read/nubis-authoring-real-time-volumetric-cloudscapes-with-the-decima-engine, https://www.guerrilla-games.com/read/nubis-evolved, https://www.schneidervfx.com/, https://www.slideshare.net/slideshow/the-realtime-volumetric-cloudscapes-of-horizon-zero-dawn/51996465, https://www.reddit.com/r/VoxelGameDev/comments/mpj8oh/how_would_i_mesh_chunks_using_a_compute_shader/

## Dynamic voxel art (adopted)

Rule: voxels never leave the grid; motion is integer-cell translation plus revoxelization from analytic sources (rotation undecided). Dataflow:

1. Seeds in: static seeds (cell xyz + type + phase ~4-8 B) plus per-frame limb vectors for animals; all motion is pure f(seed/vectors, GameTime), never staging.
2. Live extraction: limb vector -> thick-line trace -> neighbor-bit face emit; interior cells never emitted; baked face lists only for integer-translatable static topology.
3. Occupancy-mip LOD (8^3->4^3->2^3->1 OR-chain, ~73 B/type); the task picks the mip by projected AABB.
4. Task broadcasts scalars, not matrices; grid-aligned faces keep the exact-normal kill and rotation-free AABB padding.
5. Routing: grass alpha-tested opaque; clouds dithered-opaque vs OIT; shadows skip dynamics past the near cascades.
6. Uniform event layer spawns rain entities (coverage -> splash/foam), zero staging.

## Rotation, if allowed (pending)

Off-grid rotation restores matrix broadcast and bone-MAD blending but degrades the exact-normal kill to cone kill, needs rotational AABB padding, and threatens OIT pair-cancellation. Revisit only if grid-snapped motion visibly pops.
