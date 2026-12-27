# Snow addon

The snow of Snowballing, in a repository of its own. Read [README.md](README.md) for what it does and [snow/EXPERIMENT.md](snow/EXPERIMENT.md) for how the parts were chosen and measured. The game's rules for working on it are in its `addons/AGENTS.md`.

- Game code names only `SnowSurface`. `snow_map.gd` and `snow_drifts.gd` also run in SnowRoller, which has no snow system, so they must not name `SnowSurface` or a snow manager.
- The atlas on the graphics card and the collision apply the same rules separately. Change both, then run `snow/scenes/snow_physics_test.tscn` and `snow/scenes/snow_limit_test.tscn`.
- Push constants have the exact size that the shader declares, in multiples of 16 bytes.

## Maximum depth

A painted map can limit how deep the snow of a spot may ever get. SnowRoller paints these limits with its brush Cap.

- **Data:** `limit_picture` and `limit_size` of `snow_map.gd`, two values per metre in metres. `SnowMap.MAX_HEIGHT_M` stands for no limit. `write_limits` stores nothing when nothing is limited, and `find_problem` refuses a damaged picture.
- **Loading:** `_use_depth_limits` in `unified_snow_collision.gd` hands the same values to both sides. All peers load the same map, so nothing is sent.
- **Atlas:** `snow-limit.glsl` lowers what lies too high, only in tiles of 64 × 64 pixels that hold a limited spot. Everything that raises snow calls it at its end, see "Maximum depth" in `SnowComputeManager.gd`. A new way to raise snow in the atlas has to do the same. While snow falls, an eighth of the tiles is looked at in each frame, and lowered a little further than needed so that the next turns can rest: at most 4 mm at the rate of the game's weather.
- **Collision:** `limits` of a chunk and of a cluster in `snow_chunk_batch.gd` take the place of the ceiling. Compare heights with `limits[i]` there, never with `ceiling`.
- **Without limits** no shader is built, no tile is listed and the chunks hold no values, so such fields play and look exactly as before.
- **Digging** is not limited. Snow that slides or is pushed into a full spot disappears, as it does at the 2 m that hold everywhere.
