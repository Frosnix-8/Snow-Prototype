# Unified snow

Game code uses the functions declared in `scripts/snow_surface.gd`, which also defines the vocabulary. The field itself is split into layers that extend each other:

| Script | Contents |
| --- | --- |
| `snow_surface.gd` | `SnowSurface`, the contract shared with legacy tiles. |
| `unified_snow_layout.gd` | Size, atlas reservation, coordinates, lightmap, editor preview. |
| `unified_snow_weather.gd` | Snowfall and drifts. The shape of the drifts, and how they lie on painted snow, is in `snow_drifts.gd`, which tools can use without a field. |
| `unified_snow_collision.gd` | Queue, workers and physics shapes. |
| `unified_snow_stamps.gd` | Every edit. |
| `unified_snow_patches.gd` | Mesh pool, seams, shadows. |
| `unified_snow_density.gd` | Vertex grids per leaf. |
| `unified_snow.gd` | Startup and leaf selection. The only script to attach to a node. |

Run `snow/scenes/snow_experiment.tscn` with F6 in Snowballing using Forward+. Arrow keys move the camera. Hold left click to compress or right click to refill. The field starts with a depression near the raised rectangular patch. The demo's _ready makes the depressions and _physics_process raycasts on layer 8.

## Physical snow

`snow/physical_snow` (read at startup) decides whether snow moves after an edit. Off gives the previous behavior. The addon leaves it off, and Snowballing turns it on in its `project.godot`. All tuning values are in `scripts/snow_physics_values.gd`, a Resource that the atlas and the collision share. Its defaults are normal snow. What is the same for all snow is in `scripts/snow_physics.gd`.

1. An edit presses the snow, as before.
2. A share of the removed snow piles up in a rim around the edit. The rest is packed for good, so every edit that digs still loses volume. The rim takes `rim_width` of the edit's radius and stays between `rim_min_width` and `rim_max_width`.
3. Snow steeper than `stable_slope` slides, and `slide_keep` of it survives. Narrow walls only hold `narrow_slope`, so they crumble. A wall is narrow when the ground falls away steeply on both sides of its crest within one metre.

| Source | Share piled up | Result on 1 m of snow |
| --- | --- | --- |
| Footprints, walking and crouched trails, kicks, ragdolls | `displaced_share` 0.45 | Low rims up to 0.1 m |
| Diggerball trench | 0.45 | Bare ground with 0.2 m banks |
| Ball craters and hard landings (`dig_crater`) | `crater_share` 0.3 | Rims of 0.2 m (Snowball) to 0.4 m (Birdball, Snowcannon), 0.55 m for the hardest landing |
| Blizzardball crater | 0.3 | Digs at most to 1 m above the ground, so only deeper snow gets a crater |
| Scoop | 0 | No rim, because the player takes the snow. Steep edges still slide |
| Stormball, Blizzardball cloud | Adds snow | Mounds, which slide where they are too steep |
| Blizzard weather, wind drifts | None | Even rise. Drifts only settle where an edit touches them |

Pass the optional `displaced` share to a stamp function to change one source. 0 means no rim. `SNOW_SHARE`, the default, takes `displaced_share` of the current values when the edit runs. No share gets above `MAX_SHARE`.

**Other kinds of snow.** `SnowSurfaceManager.set_physics_values(values)` swaps the whole set, and null brings normal snow back. Call it right before a reset of the snow, never on snow that lies: that would start to slide by other rules, at another moment on every peer. All peers need the same values. Work that already runs on a worker keeps the set it started with. `checked()` corrects values that would break the rules: `narrow_slope` never exceeds `stable_slope`, because both sides use it to skip snow that rests, and `flow` stays at 0.125 or less, or slides would overshoot.

- **Atlas:** `snow-stamp.glsl` records what it pressed, `snow-rim.glsl` piles it up and `snow-settle.glsl` slides it at `PHYSICS_RATE`. Tiles stop as soon as their snow rests, or `SETTLE_SECONDS` after the last nearby edit. To notice rest, the manager reads the small motion buffer (one number per tile) asynchronously every `REST_CHECK` steps. The atlas itself is never read back.
- **Collision:** `snow_chunk_batch.gd` groups touching edits into a `Cluster` and does the same on workers with the 0.25 m grid, until nothing moves.
- **Agreement:** the two are computed separately and can differ. The test allows for it and prints the difference, usually under 0.1 m RMS and up to 0.23 m at single samples. Steeper slopes and higher rims raise it, because the collision has the coarser grid. Keep the rules equal on both sides.

Run `snow/scenes/snow_physics_test.tscn` in a window. `-- part=checks`, `sources`, `values`, `cost` or `pictures out=/tmp` runs one part. `sources` covers every row above at its real size. `values` runs thin and broad walls, a crater and a trail with other sets of values, and with normal snow before and after them. A game can extend the script and override `_value_sets` to test its own. Every part turns physical snow on itself, whatever the project setting says.

`SnowSurfaceManager.set_physical(enabled)` switches while the game runs, for comparisons. Every peer needs the same value, so leave it alone in a real match. In Snowballing, `tests/snow_practice.tscn` uses it to compare both kinds of snow during a bot match.

### Compared with the previous snow

One metre of snow, atlas heights, addon commit 96002ce against physical snow:

| Edit | Highest point | Snow lost |
| --- | --- | --- |
| Snowball crater | 1.00 m, now 1.16 m | 2.03 m³, now 1.58 m³ |
| Snowcannon crater | 1.00 m, now 1.44 m | 35.3 m³, now 24.7 m³ |
| Diggerball trench | 1.00 m, now 1.17 m | 12.8 m³, now 9.8 m³ |
| Wall 0.5 m wide between two trenches | 1.00 m, now 1.12 m beside the trenches and 0.91 m on the wall | 11.7 m³, now 9.2 m³ |
| Footprints 0.7 m wide, pressed to the ground | 1.00 m, now 1.07 m | 0.51 m³, now 0.36 m³ |

Snow slides back into narrow, deep holes. The footprints above end 0.66 m above the ground instead of on it.

Cost in a match with five bots and an extra ball every 0.7 s (Apple M5 Pro, 1920×1204, December 2026), as median and 95th percentile:

| ms | Previous | Physical |
| --- | --- | --- |
| Frame | 3.56, 6.38 | 3.76, 6.51 |
| Snow on the GPU | 0.04, 0.09 | 0.05, 0.15 |
| Snow on the main thread | 0.03, 0.63 | 0.04, 0.77 |

Medians of equal rounds differed by up to 0.33 ms per frame, more than physical snow adds. `part=cost` reports several times more GPU time than a match, probably because the GPU clocks down when it has little to draw. Use it to compare versions of the snow, not to predict frame times.

## Smooth surface

The atlas and the mesh never have the same density. In Arena 2 a texel covers 4.7 cm, while vertices are 4 cm apart near the camera and farther apart in the distance. Plain bilinear reads showed texels as facets where the mesh is finer, and picked single heights where it is coarser. `shaders/snow_surface.gdshaderinc` rebuilds a continuous surface instead:

- **Shape:** `smooth_snow` takes four bilinear reads one mip texel apart, which add up to a quadratic B-spline. The same reads give its exact slope, so light always matches the shape.
- **Vertices** read the mip that matches their spacing. `vertex_spacing` derives it from the camera distance alone, so leaves of different density agree along their seams.
- **Pixels** read the mip that matches their own size and take their normals from the slope. The slope cache of the older surface is only created when a field uses `CLASSIC`.
- **Near ring:** `fine_near_grid` doubles the intervals of the finest leaves within about 5 m of the camera. It uses resident grids and never changes the atlas or the collision.

`SnowSurface.surface_detail` chooses between them and can change while the game runs:

| Value | Filter | Near ring |
| --- | --- | --- |
| `FINE`, the default | Yes | Yes |
| `SMOOTH`, the cheaper choice | Yes | No |
| `CLASSIC`, the older surface | No | No |

`SnowSurface.reduced_detail` halves the intervals of every leaf and adds the near ring, so the closest metres have the spacing of `SMOOTH` and the rest half of it. It also reads one sample instead of four for the averages behind crystals and glow.

### Roughness

Roughness follows how uneven the snow is, not whether something disturbed it:

| Snow | Roughness |
| --- | --- |
| Pressed and level, such as the floor of a footprint | 0.65, with sparkling facets |
| Level and not pressed | `fresh_roughness`, 1 turns the sheen off |
| Steep walls and raised, broken edges | 1 |

The smoothness and sparkle of pressed snow are intentional, because they help players judge depth. The facets also stay on walls. `snow_evenness` uses the slope and the relief that the shader already has, so it needs no texture of its own and works the same on every surface option. As snowfall fills a track, its walls flatten and the matte edge goes away.

### Grain of broken snow

`broken_snow_grain` gives uneven snow fine grain, because roughness alone barely shows on it. It is computed noise, so it needs no texture. The grain fades out while a pixel grows from 3 to 9 mm on the snow, which happens within a few metres of the camera. `broken_grain` sets its strength: 1 by default, 0 turns it off.

### Coat of fresh snow

An icy sheen on untouched snow. `SnowSurfaceManager.fresh_coat` sets its strength on every surface, also on those added later: 0 is off, 0.4 is subtle and 0.8 is strong. The addon starts at 0 and the game decides the value. `fresh_snow_coat` in `snow.gdshader` limits the coat to thick, level snow that is not pressed and to flat viewing angles.

The coat sharpens the highlight that the snow already has. Godot's `CLEARCOAT` adds a second highlight that every light has to compute, which could cost most at night under eight spotlights. The surface test has a variant with it for comparison. Above a strength of 0.4 the highlight becomes wider and softer instead of sharper (`COAT_NARROWEST` and `COAT_WIDENING`). Without this limit, a strength of 0.6 at dusk turned about 0.25% of a wide view pure white, against 0.03% with it and 0.07% at 0.4. Thin snow has no coat, which keeps it out of the middle of wide craters.

In physical snow, `snow-settle.glsl` turns its eight slide directions from round to round so that round craters keep round walls. `snow-rim.glsl` fades out noise too fine for the atlas.

Run `scenes/snow_detail_test.tscn` for pictures on an isolated field. In Snowballing, `tests/snow_surface.tscn` compares the old and new surface in Arena 2 and times each part.

## Setup

Set the integer project setting `snow/atlas_resolution` to 2048 (default) or 4096 before launch. The setting controls both dimensions of the shared R32F target and seven-level R8 display. A full-size noise image is allocated only when generate_noise_map is called. At 4K the target and display require about 85.3 MiB together, plus 64 MiB if noise is requested. At 2K the pair takes about 21.3 MiB.

Instance `snow/scenes/unified_snow.tscn` for either a field or a snippet. Use unit scale, horizontal surfaces and a separate atlas layout from the legacy auto-indexed grids. Configure properties before adding the node. Reset between layouts with SnowSurfaceManager.reset_all_snow(1.0) to start full. Reused rectangles retain prior atlas data until reset.

| Property | Meaning |
| --- | --- |
| metres | Physical X/Z size centered on the body. Use positive multiples of spacing. |
| corner_radius | Rounds the four corners of the field, in metres, up to half its shorter side. 0 keeps the rectangle. Snow, shadow, collision, snowfall and edits all end at the round corner. |
| texels_per_square_metre | Set a positive density for each field or snippet. Each requested dimension is rounded up to a whole pixel. Zero retains the old pixel reservation, which defaults to the full atlas. |
| protect_density | Preserve this surface’s requested density when space runs out. May be enabled on several surfaces. |
| pixels, effective_density | Runtime rectangle with exclusive end and actual texels per square metre. The stored pixels property still loads old scenes. |
| geomorph | Blend mesh heights toward the next coarser triangle surface as the camera moves away. Enabled by default for fields with levels above zero. |
| levels, segments | Maximum split depth and mesh intervals per axis. Use levels = 0 for a single snippet. The default field splits down to 6 m patches. |
| prewarm_per_level | Reserve up to 36 render nodes per depth by default, capped by the number of possible leaves there. Zero trades lower startup memory for allocations during motion. |
| spacing, chunk_cells | Collision interval in metres and maximum intervals per shape edge. Defaults give a 385 × 385 grid with 64 independently writable shapes with 48 cells (12 m) per side. |
| no_collision, collision_update_ratio | Disable physics for decorative surfaces or set ticks between uploads. Set use_thread to schedule multi-chunk work on Godot’s worker pool. A single chunk runs inline. |
| source_material, snap_border | Copy the source ShaderMaterial and its artistic values. Pin the exterior ring of mesh and collision vertices to zero metres. Internal mesh edges stay free. |

## Allocating an arena

Set **Texels Per Square Metre** on every new surface and enable **Protect Density** on the main field. The demo uses 348.1956 on the protected 96 × 96 m field (1792 × 1792 pixels) and 1600 on the flexible 6 × 10 m platform (240 × 400 pixels). Both requests fit at 2K. Selecting 4K leaves more room for other surfaces at the same density. A 96 m field at 484 texels/m² needs 2112 pixels along each axis and cannot be protected at 2K.

Multiply each side in metres by the square root of the density and round up. Quadruple the density to double both dimensions. Older scenes using texels_per_metre load through a compatibility setter that squares the value.

_enter_tree in unified_snow_layout.gd collects the scene in LAYOUT_GROUP. The first _ready calls _plan_layout before any materials bind. The planner in scripts/snow_atlas_layout.gd reserves existing rectangles first. Its plan method places protected requests before flexible requests, ignoring scene order between those groups. _pack tries longest sides first without rotating surfaces. _cut splits intersecting free rectangles and removes contained ones. On overflow, a bounded binary search reduces both axes of all flexible requests by a common scale. This is a packing heuristic and may leave unused space. Actual density varies slightly because of rounding.

Check effective_density or the reduction warnings to see what fit. An impossible protected layout rejects the incoming batch with an error. If even one pixel per flexible surface cannot fit, unplaced surfaces report allocation_failed and remain disabled. Group programmatically spawned surfaces under a detached parent, then add that parent once. Previously initialized surfaces stay fixed to preserve footprints. A later spawn only competes for remaining space. To change the original priorities, reload the layout and reset snow. Run scenes/snow_layout_test.tscn at both resolutions to exercise overflow, multiple protected surfaces, late additions and impossible requests.

## Data flow

The mesh pool and collision shapes share one SnowSurface body. Player movement, scooping and projectiles call its editing methods. Each independent snippet responds to hits on that body. An edit on the field leaves nearby snippets alone.

1. world_to_surface_uv maps local X/Z to body UV. local_to_atlas_uv maps that position into region, the normalized pixels rectangle. Stamps are sized by diameter in metres. add_snow takes a rate per second and multiplies it by the physics delta once.
2. stamp_visual passes the center, two UV half extents, strength, operation and clip rectangle to request_region_stamp. request_stamp covers the full atlas for legacy callers. _pack_stamps writes 32 bytes per record. _apply_pending_stamps bounds each dispatch and orders overlapping writes. snow-stamp.glsl checks pixel_end after workgroup rounding and measures distance in ellipse coordinates.
3. At normalized distance d below one, influence is smoothstep(0, 1, 1 − d). Compression takes the maximum of the old value and the weighted strength. Accumulation subtracts weighted strength down to zero. Physical height is 2 × (1 − compression) metres. Legacy CPU grids use collision-local units and receive the corresponding scaled amount once per intersected tile.
4. _ambient_accumulate_step applies uniform snowfall. _smooth_atlas_step blends R32F into R8 using smoothing_speed and dampen_factor, then copies the target on the last settling frame. _generate_atlas_mipmaps downsamples the R8 levels. snow-mipmap-r32f.glsl is outside this active path. snow_depth clamps sampling to interior texels at the chosen mip. The shader uses patch_extent and UV_local_coordinates for each leaf and surface_bounds for the full body.
5. queue_collision_stamp bounds the stamp in global sample coordinates. _queue_snowfall puts any outstanding snowfall before the next stamp. _start_chunk_workers bins the queue into the intersected chunks. Weather before the first stamp in each chunk is combined. Later weather stays in event order. Each Batch.Chunk stores a baseline, accumulated snowfall and sparse edits, including repeated edge samples. The two copies use identical global coordinates and the same sequence of edits. No full-size CPU grid is needed in gameplay.
6. Batch.run calls Chunk.stamp for radial edits and Chunk.snow for ambient accumulation. A positive strength compresses, a negative strength refills and zero reach indicates uniform snowfall. Height is stored in shape-local units, with ceiling equal to maximum metres divided by sample spacing. Chunk.interior excludes pinned borders. Saturated chunks skip weather until compression. Each group uses up to four workers and touches no scene or physics resources.
7. _physics_process polls for completion. _finish_chunk_workers queues changed chunks for publication and removes only the submitted prefix from queued_edits. The main thread rebuilds one pending shape per eligible tick, with a second nearby slot on a multiplayer server. Scoop hints and current and predicted positions of locally authoritative snow_collision_focus nodes get priority. The server considers all such nodes. Every eighth turn reserves the first slot for the oldest pending chunk. Distance only affects publication order. Later stamps stay queued. One group per field can run at a time. reset_collision_heights and _exit_tree join and discard outstanding results. Chunk.reset restores samples and pins exterior edges.
8. _update_tree checks every six ticks after one metre of movement or a shadow setting change. _collect_leaves builds the target partition. Unchanged rectangles keep their nodes. _make_patch binds depth-specific uniforms once and _acquire_patch reuses hidden nodes from the matching pool. _edge_stride checks aligned ancestors across each edge. Only changed strides are uploaded. The vertex shader interpolates between displaced endpoints to join resolutions.

## Sideways camera transitions

Pooled meshes stay at the field origin. Moving a reused node previously caused physics interpolation to draw it between two unrelated leaves for part of a tick. The shader adds patch_center in local metres before displacement so all leaves share the same model-view transform. _acquire_patch sets the matching custom_aabb from the leaf footprint and maximum displacement so the renderer can still cull individual meshes. Legacy meshes use a zero offset. vertex_height applies snap_border to coarse endpoints before edge interpolation.

With geomorph enabled, morph_levels stores the maximum subdivision depth and root_distance is the root split radius. morph_height uses the main camera even in shadow passes. It blends through the final quarter of each split radius. grid_height reconstructs the coarser PlaneMesh triangles on the surface UV grid. A fine edge uses leaf_size to compute the same camera distances as its neighbour at both endpoints. This adds vertex texture reads during blending. Disable geomorph for an A/B comparison. Collision samples and quadtree scheduling stay fixed.

Run scenes/snow_seam_test.tscn with physics interpolation enabled, a graphical renderer and --fixed-fps 120 at 60 physics ticks per second. It moves sideways at 12 m/s across a five-level field with prewarming disabled and several craters. A 240 × 160 viewport checks each rendered frame for exposed magenta background. On Metal the 2K replay detected gaps in 12 of 453 frames before the fix and zero after. The 4K replay also passed. This checks visible holes within the field. Fine detail may still change when a coarser mesh replaces a finer mesh.

## Compatibility

Unified fields and LegacySnowTile both extend SnowSurface, so game code can treat them alike. SnowSurfaceManager queries half_extents for rectangular bounds. publish_collision_now waits for workers and uploads every queued edit, which can stall the frame. Normal scheduled updates can incur a further physics tick or more while workers finish.

compress_to_height is the only edit sent through RPC. Peers replay footsteps, trails and craters themselves. Legacy tiles do not have that RPC. The published_heights property lazily assembles a cached snapshot of **published** heights in metres for readers. Treat it as read-only. Repeatedly reading it after each upload recreates the full grid. Prefer raycasts or the relevant chunk’s published shape. Migrating an arena still requires replacing the grid and choosing surface densities.

Run scenes/snow_chunk_test.tscn in a debug build with the snow autoloads enabled. It checks retained nodes, coverage and edge strides against exhaustive search, normal job completion, synchronous/threaded equality, stamps arriving during a batch, forced publication, reset and deletion during work, partial chunks, snippet borders, finding a turned field by distance and legacy storage.

## Measurements and limits

Godot 4.7.1, Forward+ Metal, M5 Pro, isolated add-on run. Reset to 25% height. Apply twelve calls at rate 0.002 and one at 20, each with a 24 m diameter at 60 physics ticks/s. After settling, sample along X at 0, 4, 8 and 12 m. CPU heights were 1.1675, 0.9944, 0.6730 and 0.5000 m. Raycasts agreed within 0.000001 m. Nearest R32F texels were within 0.7 mm and R8 samples within 2 mm at both resolutions. Quantization, grid interpolation, LOD and smoothing during active stamps can produce larger visible differences.

GPU parity was rechecked with 64-cell chunks after the worker refactor. The chunk regression scene checks CPU results. A separate local comparison used Godot 4.7.1 Metal at 4K atlas resolution on the same M5 Pro. Each median covers 15 trials with a reset to 25% height outside timing. Legacy used 256 six-metre tiles with the existing worker function dispatched via a three-worker group for timing. The first unified comparison used 144 chunks of 32 cells per side with up to four workers. Completion measures elapsed time including scheduling, math and shape publication, excluding rendering. These are isolated pipeline timings with different collision resolutions and worker budgets.

| Workload | Legacy completion | Unified completion | Unified submission | Unified publication |
| --- | ---: | ---: | ---: | ---: |
| 13 storm stamps at rate 0.002, diameter 24 m | 17.81 ms | 2.90 ms | 0.081 ms | 0.098 ms |
| 1 cm ambient refill across the field | 4.57 ms | 2.15 ms | 0.042 ms | 0.732 ms |
| One step at (3, 0, 3) | 0.084 ms | 0.012 ms | 0.011 ms | under 0.001 ms |

A 200-frame replay moved the camera one metre per frame at Y = 9 and Z = 12, forcing a tree check each frame at 480 × 320. Median tree CPU time fell from 0.617 to 0.093 ms and p95 from 1.022 to 0.483 ms. Frame intervals still peaked around 19 ms. Full-match stutter and multiplayer remain unverified.

Repeating this workload with 16 and 64 cells per side favored **64** for the default 96 m field. Explicit scene overrides still take precedence.

| Cells per side | Shapes | Storm total | Weather total | Weather publication | Step total |
| --- | ---: | ---: | ---: | ---: | ---: |
| 16 | 576 | 3.73 ms | 8.93 ms | 7.04 ms | 0.022 ms |
| 32 | 144 | 2.90 ms | 2.15 ms | 0.732 ms | 0.012 ms |
| 64 | 36 | 2.70 ms | 1.59 ms | 0.288 ms | 0.014 ms |

Legacy weather publication took 0.319 ms. Smaller chunks reduce work per local edit but increase shape count. Staggering shape uploads would need a way to keep shared edges synchronized. At 4K a full pass covers four times the pixels of 2K. Local updates now use the regional path below.

## Fields side by side

The snow of a field drops to its base in the outermost row, so two fields that only touch leave a groove. To make one surface of them, let them overlap by 0.5 m at the same height, or by 1 m when both have rounded corners, and give both the same heights there.

`_spread_stamp` in `unified_snow_stamps.gd` then keeps them equal. It gives each edit to every other field that is level with the edited one and lies under the circle. Fields count as level when their ground differs by at most 0.02 m at the place of the edit. Each field cuts the circle off at its own border, and piles up only the snow it lost itself, so the rim of physical snow is not doubled. Callers edit one field and must not spread an edit themselves.

A Diggerball can dig on several floors at once. `_dig_path` in `snowball4.gd` of the game is responsible for the floors: it calls one field on each, picked by `SnowSurfaceManager.get_separate_surfaces`. The addon is responsible for all level neighbours of that field, also across a gap and when the ball is just outside the called field.

Run `scenes/snow_join_test.tscn` after a change. It needs a rendering device and compares a pair of joined fields with one large field: straight, turned and rounded, with plain and physical snow. `-- part=paths` checks a Diggerball path over fields that touch, leave a gap or lie on several floors, in every order of the fields. `-- part=cost` measures the time per edit. On an M5 Pro an edit takes 1.5 µs with one field in the scene, 2.0 µs with a second field above it, and 3.7 µs across a join.

## Agreement between peers

Each peer presses its own snow from the same events. Measured on 2026-12-25 with a headless host and guest on one machine, at 60 and 240 FPS both ways round, with 60 and 60 as the control:

- Marks sent with exact numbers (scoops, kicks) leave identical plain snow. Physical snow differs by 0 to 2.1 cm at the 95th percentile, and by up to 27 cm in a few isolated 25 cm cells.
- Diggerball paths leave identical collision in physical snow since 2026-12-27, and an atlas that differs by at most 4 cm in single pixels. Their pieces reach each peer in other ticks, so `dig_path` lets the walls slide only `PATH_PAUSE_S` after the last piece, all in one batch. Run `snow_physics_test.tscn` with `-- part=paths` after a change.
- Trails and footprints follow each peer's own smoothed position of the player, so their edges shift by up to about one cell. In pressed cells the mean difference is about 5.5 cm for plain and 3 to 4.5 cm for physical snow, with single edge cells up to 99 and 54 cm.
- Differences stay the same for 20 seconds after the last mark. They neither settle nor grow without new marks. Frame rate does not cause them.
- The visible atlas differs by about 2 cm at the 99th percentile between 60 and 240 FPS with physical snow, no more than between 60 and 61 FPS. Plain snow ends up identical.

## Regional display updates

SnowComputeManager.regional_updates defaults to true. Set it to false before stamping to compare with the previous full-atlas behavior. The R32F stamp order, CPU heights and artistic material parameters are unchanged.

- _mark_region expands a clipped stamp to REGION_SIDE (64) pixel boundaries. One block maps to one pixel in mip six. Overlapping rectangles and neighbours that form a solid rectangle merge. Independent stamps can remain far apart without processing the intervening snow.
- history holds the current frame and up to two older generations. _plan_regions walks newest first. _subtract removes coverage already claimed by newer stamps. The resulting regions never overlap, so a pixel blends at most once per frame. exact_start marks the first rectangle on its third and final update. A stamp elsewhere no longer postpones this exact R32F to R8 conversion. Moving stamps can therefore look different during settling, particularly near block boundaries.
- _dispatch_region writes the destination origin and exclusive end in mip pixels to the first 16 bytes of the push constants. Smoothing adds speed and damping at offsets 16 and 20. Both shaders discard padding from 8 × 8 workgroups. The 2 × 2 reduction uses aligned inputs, so no additional border is needed. A barrier separates each pair of dependent levels.
- _invalidate_all restarts the full three-frame cycle after a reset, during global snowfall or when more than REGION_LIMIT (12) rectangles would be required. This bounds dispatch count and can reduce savings during dense play. Idle frames skip both passes.

Run scenes/snow_region_test.tscn in a debug build at each atlas resolution. Debug textures allow readback for this test. The test hashes every byte across all seven levels for each selected frame. Both 2K and 4K matched the full-atlas reference during stationary settling and after motion, clipped overlapping stamps, atlas-edge hits, reset, fragmentation fallback and global snowfall. The single test stamp covered 128 × 128 display pixels at both resolutions, or about 0.098% of the 4K base level.

An isolated 4K stress run on the same Metal device alternated compression and refill at UV (0.313, 0.493) with radius 0.007. It issued 96 complete update cycles per rendered frame at 480 × 320, with VSync disabled. After six warm-up frames, 30-frame median wall times were about 35 ms for full passes and 2–7 ms for regional passes across repeated runs. Extra CPU planning and dispatches can offset gains for scattered stamps. These wall times include submission and presentation and do not predict match FPS.

Godot references include [HeightMapShape3D](https://docs.godotengine.org/en/stable/classes/class_heightmapshape3d.html) and [compute dispatch and resource management](https://docs.godotengine.org/en/stable/tutorials/shaders/compute_shaders.html).
