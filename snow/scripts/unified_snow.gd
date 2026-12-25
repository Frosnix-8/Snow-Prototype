@tool
extends "unified_snow_density.gd"
## A rectangular snow field with chunked collision and an adaptive mesh. Attach this script to a field.
##
## This file starts the field up and decides each few ticks which leaves of the quadtree to draw. Everything else
## lives in the layers it extends:[br]
## - [code]snow_surface.gd[/code]: the functions game code may call.[br]
## - [code]unified_snow_layout.gd[/code]: size, atlas rectangle, coordinates, editor preview.[br]
## - [code]unified_snow_weather.gd[/code]: snowfall and wind drifts.[br]
## - [code]unified_snow_collision.gd[/code]: chunks, workers and physics shapes.[br]
## - [code]unified_snow_stamps.gd[/code]: footsteps, craters, scoops and added snow.[br]
## - [code]unified_snow_patches.gd[/code]: mesh patches, seams and shadows.[br]
## - [code]unified_snow_density.gd[/code]: vertex grids per leaf.[br]
## Mesh detail must never change the atlas reservation or the collision grid.

## Physics ticks between two updates of the mesh.
const TREE_UPDATE_INTERVAL := 6

## Blend toward parent triangles with camera distance before the tree swaps meshes.
@export var geomorph := true
## Use projected LOD, smooth vertex normals, and coarse shadows without a launch override.
@export var optimized_rendering := false
## Fade packed-crystal relief from 8 to 16 metres. Retain the broader ice glow.
@export var fade_distant_crystals := true

## Camera and view direction of the last partition.
var lod_camera: Camera3D
## View direction of the last partition. A large enough turn builds a new one for irregular grids.
var lod_view := Vector3.ZERO
## Splits collected for the next partition, see [member split_rects].
var next_split_rects: Dictionary[Rect2, bool] = {}
## Settings applied by the last update, to notice changes.
var last_regular_morph := false
## Value of fade_distant_crystals that the material has now.
var last_crystal_fade := false
## Intervals per leaf edge of the regular grids. 0 for irregular grids and -1 before the first update.
var previous_regular_intervals := -1
## Whether the classic surface takes its vertex normals from the slope cache. The smooth surface does not need them.
var reads_slopes := false

#region Startup

## Start the field, or only its preview inside the editor.
func _ready() -> void:
	set_physics_process(false)
	if Engine.is_editor_hint():
		_start_editor_preview()
		return
	snow_mesh.hide()
	height_collision.disabled = true
	if not _reserve_region():
		return
	material = source_material
	_bind_atlas_texture()
	_find_baked_lightmap()
	_build_patches()
	if not no_collision:
		_build_shapes()
		reset_collision_heights(0.0)
	SnowSurfaceManager.register_surface(self)
	set_physics_process(true)
	_select_rendering_profile()

## Show the flat plane used for lightmap baking and report the texture size.
func _start_editor_preview() -> void:
	_update_editor_mesh()
	_print_editor_texture_resolution.call_deferred()

## Choose the renderer. The SNOWBALLING_SNOW_PROTOTYPE environment variable overrides it for experiments.
func _select_rendering_profile() -> void:
	var prototype_mode := OS.get_environment("SNOWBALLING_SNOW_PROTOTYPE")
	match prototype_mode:
		"adaptive":
			configure_level_of_detail(1.6, 0.0, true)
		"direct":
			configure_level_of_detail(0.0, 0.0, false)
		"geometry_pixel":
			configure_level_of_detail(1.6, 0.0, false, true)
		"geometry", "smooth":
			_enable_optimized_rendering()
		"smooth_caster":
			material.set_shader_parameter("prototype_smooth_vertex_normal", true)
			configure_level_of_detail(1.6, 0.0, false, true, true)
		"box":
			material.set_shader_parameter("prototype_box_gradient", true)
			configure_level_of_detail(1.6, 0.0, false, true)
		"combined":
			material.set_shader_parameter("prototype_fast_clamp", true)
			material.set_shader_parameter("prototype_filtered_slope", true)
			configure_level_of_detail(1.6, 26.0, false, true)
		"":
			if optimized_rendering:
				_enable_optimized_rendering()
			else:
				_update_tree()
		_:
			_update_tree()

## Keep material switches local to this field, including when scenes share a resource.
## The SNOW_SHADING environment variable leaves parts out for comparisons: baseline, cache, screen, relief or all.
func _enable_optimized_rendering() -> void:
	if debug_print:
		print("[SNOW] %s: optimized rendering" % get_path())
	material = material.duplicate() as ShaderMaterial
	var shading := OS.get_environment("SNOW_SHADING")
	material.set_shader_parameter("fade_by_pixel_size", shading in ["", "screen", "all"])
	reads_slopes = shading in ["", "cache", "all"]
	if shading == "relief":
		var variant := Shader.new()
		variant.code = "#define TEST_RELIEF\n" + material.shader.code
		material.shader = variant
	_cache_snow_bounds()
	material.set_shader_parameter("prototype_smooth_vertex_normal", true)
	for patch in patches:
		patch.material_override = material
	grazing_density_curve = true
	if adaptive_vertices_per_pixel > 0.0:
		_prepare_grids()
	configure_level_of_detail(1.6, 0.0, false, true)

## Tell the shader which surface to draw. See snow_surface.gdshaderinc.
## The vertices sample the atlas at the mip that matches their spacing at each distance.
func _apply_smooth_surface() -> void:
	material.set_shader_parameter("smooth_surface", smooth_surface)
	var simple_averages := reduced_averages or OS.get_environment("SNOWBALLING_SNOW_PROTOTYPE") == "combined"
	material.set_shader_parameter("prototype_single_tap_averages", simple_averages)
	_bind_cached_slopes(reads_slopes and not smooth_surface)
	material.set_shader_parameter("vertex_spacing", _vertex_spacing_curve())

## Hand the strength of the sheen to this field's material.
func show_fresh_coat(strength: float) -> void:
	material.set_shader_parameter("fresh_coat", strength)

## Let the shader read the slope cache, or stop it. The first use of the cache creates its texture.
func _bind_cached_slopes(cached: bool) -> void:
	if cached:
		SnowComputeManager.require_slopes()
		material.set_shader_parameter("cached_slopes", SnowComputeManager.slope_texture)
	material.set_shader_parameter("use_cached_slopes", cached)

## Spacing of the vertices over the distance, as atlas mips: x + y * log2(metres), and never below z.
## Zero without regular grids, whose spacing follows no such curve.
func _vertex_spacing_curve() -> Vector3:
	var regular := optimized_rendering and adaptive_vertices_per_pixel > 0.0 and not experimental_irregular_lod
	if not regular or regular_ranges.is_empty():
		return Vector3.ZERO
	var texel := metres.x / pixels.size.x
	var finest := _spacing_mip(tree_depth, texel) - float(fine_near_grid)
	# The first range ends where the second finest level takes over. From there the spacing doubles with every range.
	var growth := 1.0 / (log(regular_step) / log(2.0))
	var at_one_metre := _spacing_mip(maxi(tree_depth - 1, 0), texel) - growth * log(regular_ranges[0]) / log(2.0)
	return Vector3(at_one_metre, growth, finest)

## Distance between the vertices of a level, as the atlas mip whose texels are as large.
func _spacing_mip(level: int, texel: float) -> float:
	return log(metres.x / (1 << level) / _regular_grid(level).x / texel) / log(2.0)

## Cache valid texel centres in atlas UVs on this field's private material.
## Empty mip interiors keep the shader's small-reservation fallback.
func _cache_snow_bounds() -> void:
	for mip in [0, 3, 6]:
		var side := float(SnowComputeManager.atlas_resolution) / float(1 << mip)
		var lo := ((region.position * side).ceil() + Vector2.ONE * 0.5) / side
		var hi := ((region.end * side).floor() - Vector2.ONE * 0.5) / side
		var bounds := Vector4(lo.x, lo.y, hi.x, hi.y) if lo.x <= hi.x and lo.y <= hi.y else Vector4.ZERO
		material.set_shader_parameter("atlas_bounds_%d" % mip, bounds)

## Set how leaves split and cast shadows, then rebuild. The atlas and collision are unaffected.[br]
## [param error_px] and [param cast_range] are described at [member max_screen_error_px] and [member shadow_range].
func configure_level_of_detail(error_px: float, cast_range: float, blend_levels: bool, use_coarse_shadows := false, use_simple_shadow_material := false) -> void:
	max_screen_error_px = maxf(error_px, 0.0)
	shadow_range = maxf(cast_range, 0.0)
	geomorph = blend_levels
	coarse_shadows = use_coarse_shadows
	simple_shadow_material = use_simple_shadow_material
	split_rects.clear()
	shadow_setting = -1
	focus = Vector3.INF
	_update_tree()

#endregion

## Advance the collision every tick and the mesh every few ticks.
func _physics_process(delta: float) -> void:
	_update_collision(delta)
	if ticks % TREE_UPDATE_INTERVAL == 0:
		_update_tree()

#region Level of detail

## Refresh the mesh now, for example after a graphics setting changed.
func update_level_of_detail() -> void:
	_update_tree()

## Rebuild the visible leaves when the camera or a setting changed enough. Unchanged leaves keep their patch.
func _update_tree() -> void:
	var camera := get_viewport().get_camera_3d()
	# Work out which grids are wanted.
	var adaptive_requested := optimized_rendering and OS.get_environment("SNOWBALLING_SNOW_PROTOTYPE").is_empty()
	var adaptive := adaptive_requested and adaptive_vertices_per_pixel > 0.0 and camera != null
	var regular := adaptive and not experimental_irregular_lod
	var morph := regular and regular_geomorph
	# Notice changed settings.
	var morph_changed := morph != last_regular_morph
	last_regular_morph = morph
	if regular and _update_regular_ranges():
		split_rects.clear()
		morph_changed = true
	if adaptive_requested:
		_apply_crystal_fade()
	var wanted_density := adaptive_vertices_per_pixel if adaptive else 0.0
	var surface_changed := _read_surface_settings()
	var intervals := leaf_intervals if regular else 0
	var density_changed := adaptive_target != wanted_density or previous_regular_intervals != intervals
	previous_regular_intervals = intervals
	if surface_changed:
		density_changed = true
	if density_changed or morph_changed:
		_apply_smooth_surface()
	var grids_changed := density_changed
	if adaptive and not regular:
		density_changed = _update_distance_settings() or density_changed
		grids_changed = _track_view(camera, density_changed)
	adaptive_target = wanted_density
	# Bring the shared planes up to date.
	if density_changed and not adaptive:
		_restore_fixed_grids()
	if grazing_density_curve:
		_update_grazing_pitch(camera, adaptive, density_changed)
	_refresh_segments()
	var target := to_local(camera.global_position) if camera else Vector3.ZERO
	var previous_lod := root_lod
	if adaptive:
		_prepare_adaptive_root(density_changed)
	else:
		_update_root_lod(target)
	# Stop here when nothing visible would change.
	var shadows_changed := morph_changed or shadow_setting != shadow_quality or previous_lod != root_lod
	var view := -camera.global_basis.z if camera else Vector3.ZERO
	var turned := not regular and max_screen_error_px > 0.0 and lod_view.dot(view) < 0.9976
	if (not shadows_changed and not turned and not density_changed and not grids_changed
			and (tree_depth == 0 or focus.distance_squared_to(target) < 1.0)):
		return
	focus = target
	lod_camera = camera
	lod_view = view
	shadow_setting = shadow_quality
	var ring_moved := _partition_field()
	if not shadows_changed and shadow_range <= 0.0 and leaves == partition.keys():
		if grids_changed or (regular and ring_moved):
			_update_adaptive_grids(camera)
		return
	_retire_missing_leaves()
	_show_leaves(adaptive, morph, shadows_changed)
	if adaptive:
		_update_adaptive_grids(camera)

## Tell the shader about a changed crystal fade setting.
func _apply_crystal_fade() -> void:
	if last_crystal_fade == fade_distant_crystals:
		return
	material.set_shader_parameter("fade_distant_crystals", fade_distant_crystals)
	last_crystal_fade = fade_distant_crystals

## Put the fixed planes back on every leaf after the resident grids were turned off.
func _restore_fixed_grids() -> void:
	root_lod = -1
	for rect in leaves:
		var patch := active[rect]
		patch.mesh = planes[partition[rect]]
		patch.set_instance_shader_parameter("patch_segments", Vector2(segments))
		patch.set_instance_shader_parameter("edge_strides", seams[rect])

## Follow the view angle for the grazing density curve, in coarse steps.
func _update_grazing_pitch(camera: Camera3D, adaptive: bool, force: bool) -> void:
	# Resident grids already account for pitch. Keep fallback and shadow meshes at
	# a fixed shallow angle so turns never resize shared planes.
	if adaptive:
		grazing_curve_pitch = 0.25
		return
	var down := 1.0
	if camera and camera.projection == Camera3D.PROJECTION_PERSPECTIVE:
		down = maxf(camera.global_basis.z.dot(global_basis.y.normalized()), 0.0)
	if force or grazing_curve_pitch < 0.0 or absf(down - grazing_curve_pitch) >= 0.10:
		grazing_curve_pitch = down

## Build the resident and shadow grids ahead of use, so none is built while the camera moves.
func _prepare_adaptive_root(density_changed: bool) -> void:
	if not grid_library:
		_prepare_grids()
	if density_changed or root_lod == -1:
		for level in tree_depth + 1:
			_shadow_grid(level).get_rid()
	root_lod = tree_depth

## Choose the leaves for the current focus. Fills [member partition] without touching any node.
## Returns whether a split or the near ring changed.
func _partition_field() -> bool:
	partition.clear()
	next_split_rects.clear()
	_collect_leaves(Rect2(Vector2.ZERO, Vector2.ONE), 0)
	var changed := split_rects != next_split_rects
	split_rects.assign(next_split_rects)
	return changed

## Collect the target leaves without changing any render nodes.
func _collect_leaves(rect: Rect2, level: int) -> void:
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	var size := rect.size * metres
	var gap := ((Vector2(focus.x, focus.z) - center).abs() - size * 0.5).max(Vector2.ZERO)
	var distance_sq := gap.length_squared() + focus.y * focus.y
	var split := level < tree_depth and distance_sq < NEAR_SPLIT_SQ * (1 << (2 * (tree_depth - level - 1)))
	var regular := adaptive_target > 0.0 and not experimental_irregular_lod
	if regular and level < tree_depth:
		# Match the shader reference plane in XYZ. Reserve extra travel for
		# the six-tick tree cadence independently of snow compression.
		var vertical := focus.y - SNOW_MAX_HEIGHT * 0.5
		distance_sq = gap.length_squared() + vertical * vertical
		var reach := regular_ranges[tree_depth - level - 1] * (7.0 / 6.0)
		if split_rects.has(rect):
			reach *= HOLD_REACH
		split = distance_sq < reach * reach
	elif regular:
		var vertical := focus.y - SNOW_MAX_HEIGHT * 0.5
		if _in_near_ring(gap.length_squared() + vertical * vertical, split_rects.has(rect)):
			next_split_rects[rect] = true
	elif split and max_screen_error_px > 0.0 and is_instance_valid(lod_camera):
		split = distance_sq < NEAR_SPLIT_SQ or _exceeds_screen_error(rect, center, size)
	if not regular and not split and level < tree_depth and adaptive_target > 0.0:
		# Free a large projected patch from the per-mesh subdivision ceiling.
		var counts := _adaptive_grid_counts(lod_camera, rect, level, Vector2i.ZERO)
		var threshold := 172 if split_rects.has(rect) else 208
		split = maxi(counts.x, counts.y) > threshold
	if split:
		if regular or max_screen_error_px > 0.0:
			next_split_rects[rect] = true
		for offset in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN, Vector2.ONE]:
			_collect_leaves(Rect2(rect.position + offset * rect.size * 0.5, rect.size * 0.5), level + 1)
		return
	partition[rect] = level

## Estimate the projected vertical error at the closest point of this patch.
## This first experiment uses a spacing-based estimate rather than a live atlas error bound.
func _exceeds_screen_error(rect: Rect2, center: Vector2, size: Vector2) -> bool:
	var closest := Vector2(focus.x, focus.z).clamp(center - size * 0.5, center + size * 0.5)
	var base := to_global(Vector3(closest.x, SNOW_MAX_HEIGHT * 0.5, closest.y))
	# Keep distance refinement around the near plane and just behind the camera.
	if lod_camera.is_position_behind(base):
		return true
	var spacing_m := (size / Vector2(lod_reference_segments)).length()
	var displaced := base + Vector3.UP * minf(spacing_m * 0.24, 0.15)
	var error_px := lod_camera.unproject_position(base).distance_to(lod_camera.unproject_position(displaced))
	error_px *= get_viewport().scaling_3d_scale
	var threshold := max_screen_error_px * (0.85 if split_rects.has(rect) else 1.15)
	return error_px > threshold

## Give every leaf of the partition a patch and submit only what changed.
func _show_leaves(adaptive: bool, morph: bool, shadows_changed: bool) -> void:
	leaves.assign(partition.keys())
	visible_count = leaves.size()
	for rect in leaves:
		var level := partition[rect]
		var added := not active.has(rect)
		if added:
			active[rect] = _acquire_patch(rect, level)
		var patch := active[rect]
		if added or shadows_changed:
			_set_patch_level(patch, level, adaptive, morph)
		var strides := _edge_strides_of(rect)
		var seams_changed := added or seams[rect] != strides
		if seams_changed:
			patch.set_instance_shader_parameter("edge_strides", strides)
			seams[rect] = strides
		if shadows_changed or seams_changed or shadow_range > 0.0:
			_sync_patch_shadows(patch, rect, level, strides, shadows_changed or seams_changed)
		if added:
			patch.show()

## Tell the shader how detailed a patch is and how it blends into its parent.
func _set_patch_level(patch: MeshInstance3D, level: int, adaptive: bool, morph: bool) -> void:
	var lod := tree_depth - level
	if level == 0:
		lod = root_lod
		patch.set_instance_shader_parameter("patch_segments", Vector2(_target_segments(lod)))
	patch.set_instance_shader_parameter("lod_level", lod)
	# Negative levels select the lightweight regular path without another instance uniform.
	var levels_to_blend := -float(tree_depth) if morph else (float(tree_depth) if geomorph and not adaptive else 0.0)
	patch.set_instance_shader_parameter("morph_levels", levels_to_blend)
	patch.set_instance_shader_parameter("root_distance", regular_ranges[lod] if morph else _root_distance())

#endregion
