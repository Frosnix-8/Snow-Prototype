# Unified snow prototype

Run `snow/scenes/snow_experiment.tscn` with F6 in Snowballing using Forward+. Arrow keys move the camera. Hold left click to compress or right click to refill. The field starts with a depression near the raised rectangular patch. The demo's _enter_tree scales both pixel rectangles before registration, _ready makes the depressions, and _physics_process raycasts on layer 8.

## Setup

Set the integer project setting `snow/atlas_resolution` to 2048 (default) or 4096 before launch. The setting controls both dimensions of the shared R32F target and seven-level R8 display. A full-size noise image is allocated only when generate_noise_map is called. At 4K the target and display require about 85.3 MiB together, plus 64 MiB if noise is requested. At 2K the pair takes about 21.3 MiB.

Instance `snow/scenes/unified_snow.tscn` for either a field or a snippet. Use unit scale, horizontal surfaces and a separate atlas layout from the legacy auto-indexed grids. Configure properties before adding the node. Reset between layouts with SnowSurfaceManager.reset_all_snow(1.0) to start full. Reused rectangles retain prior atlas data until reset.

| Property | Meaning |
| --- | --- |
| metres | Physical X/Z size centered on the body. Use positive multiples of spacing. |
| pixels | Rect2i in atlas pixels, exclusive end. Empty size claims the full atlas. Allocate disjoint rectangles manually. A 6 m tile can use 128 × 128 or any fitting resolution. |
| levels, segments | Maximum split depth and mesh intervals per axis. Use levels = 0 for a single snippet. The default field splits down to 6 m patches. |
| spacing, chunk_cells | Collision interval in metres and maximum intervals per shape edge. Defaults give a 385 × 385 grid with 144 independently writable shapes. |
| no_collision, collision_update_ratio | Disable physics for decorative surfaces or set ticks between uploads. The prototype applies CPU events on the main thread. The inherited use_thread switch belongs to legacy tiles. |
| source_material, snap_border | Copy the source ShaderMaterial and its artistic values. Pin the exterior ring of mesh and collision vertices to zero metres. Internal mesh edges stay free. |

## Data flow

The mesh pool and collision shapes share one Snow_Tile body. Player movement, scooping and projectiles can call its inherited event methods. Each independent snippet responds to hits on that body. An event on the field leaves nearby snippets alone.

1. world_to_tile_uv maps local X/Z to body UV. local_to_atlas_uv maps that position into region, the normalized pixels rectangle. The legacy radius argument is a diameter in metres. on_accumulative_exposion keeps its existing spelling and passes a rate to on_accumulate_event, which multiplies by the physics delta once.
2. GPU_snow_compression_event passes the center, two UV half extents, strength, operation and clip rectangle to request_region_stamp. request_stamp covers the full atlas for legacy callers. _pack_stamps writes 32 bytes per record. _apply_pending_stamps bounds each dispatch and orders overlapping writes. snow-stamp.glsl checks pixel_end after workgroup rounding and measures distance in ellipse coordinates.
3. At normalized distance d below one, influence is smoothstep(0, 1, 1 − d). Compression takes the maximum of the old value and the weighted strength. Accumulation subtracts weighted strength down to zero. Physical height is 2 × (1 − compression) metres. Legacy CPU grids use collision-local units and receive the corresponding scaled amount once per intersected tile.
4. _ambient_accumulate_step applies uniform snowfall. _smooth_atlas_step blends R32F into R8 using smoothing_speed and dampen_factor, then copies the target on the last settling frame. _generate_atlas_mipmaps downsamples the R8 levels. snow-mipmap-r32f.glsl is outside this active path. snow_depth clamps sampling to interior texels at the chosen mip. The shader uses patch_extent and UV_local_coordinates for each leaf and surface_bounds for the full body.
5. CPU_queue_event_radial edits only grid points inside the footprint. _apply_weather integrates pending blizzard height before stamps and scheduled uploads. _flush_shapes copies dirty regions into HeightMapShape3D.map_data, converting metres to local units. Adjacent shapes share edge samples. TMP_CPU_heightmap_reset fills the grid and refreshes all shapes.
6. _update_tree revisits the camera every six ticks after at least one metre of movement. _visit recursively splits near rectangles, reusing planes by level and patches by traversal order. _edge_stride finds the coarser neighbour for each edge. The vertex shader interpolates between its displaced endpoints to join the two resolutions.

## Measurements and limits

Godot 4.7.1, Forward+ Metal, M5 Pro, isolated add-on run. Reset to 25% height. Apply twelve calls at rate 0.002 and one at 20, each with a 24 m diameter at 60 physics ticks/s. After settling, sample along X at 0, 4, 8 and 12 m. CPU heights were 1.1675, 0.9944, 0.6730 and 0.5000 m. Raycasts agreed within 0.000001 m. Nearest R32F texels were within 0.7 mm and R8 samples within 2 mm at both resolutions. Quantization, grid interpolation, LOD and smoothing during active stamps can produce larger visible differences.

The batch took about 9 ms total for 13 CPU events and about 1.1 ms to publish 16 of 144 chunks. Four camera poses selected 40, 58, 1 and 13 leaves with full area coverage. A three-tile legacy test submitted one GPU stamp and returned equal shared-edge heights. These are isolated samples. Full matches, multiplayer, visual seam inspection and comparative frame timings remain unmeasured.

Full-field weather still visits every collision sample and shape. At 4K each full-frame smoothing and mip pass processes four times the pixels of 2K. Profile sustained weather separately from local footprints. The next CPU experiment should track chunks below full height and skip saturated regions. The next GPU experiment should track dirty rectangles across settling frames and propagate their bounds down the mip chain.

Godot references include [HeightMapShape3D](https://docs.godotengine.org/en/stable/classes/class_heightmapshape3d.html) and [compute dispatch and resource management](https://docs.godotengine.org/en/stable/tutorials/shaders/compute_shaders.html).
