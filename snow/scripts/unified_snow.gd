@tool
extends Snow_Tile
## Implements rectangular snow fields with chunk physics and adaptive mesh patches.
## Changing mesh detail must preserve atlas allocation and the physics sample grid.

## One axis-aligned snow body. Mesh LOD and collision partitions are independent.

## Local X/Z dimensions in metres, snapped to whole collision cells.
@export var metres := Vector2(96, 96):
	set(value):
		metres = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
			_update_editor_mesh()
			_print_editor_texture_resolution()
## Height of the flat lightmap surface above the ground origin, used in the editor.
@export_range(0.0, SNOW_MAX_HEIGHT, 0.01, "suffix:m") var lightmap_height := 1.0:
	set(value):
		lightmap_height = clampf(value, 0.0, SNOW_MAX_HEIGHT)
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_mesh()
## Adds ambient fill to the gameplay snow when this field has a baked lightmap.
@export_range(0.0, 1.0, 0.01) var baked_ambient_fill := 0.0
## Requested texels per square metre. 1600 gives 40 samples per metre on each axis.
## Zero retains the legacy pixels reservation.
@export_range(0, 1000, 0.0001, "or_greater", "suffix:texels/m²") var texels_per_square_metre := 0.0:
	set(value):
		texels_per_square_metre = value
		if Engine.is_editor_hint() and is_node_ready():
			_print_editor_texture_resolution()
## Compatibility alias for older saved scenes and scripts using linear density.
var texels_per_metre: float:
	get:
		return sqrt(texels_per_square_metre)
	set(value):
		texels_per_square_metre = value * value
## Preserve this request on overflow. Multiple bodies may be protected.
@export var protect_density := false
## Resolved rectangle. Legacy scenes with zero density can still specify a fixed reservation.
@export_storage var pixels := Rect2i()
## Force the outer row of vertices and collision samples to the base plane.
@export var snap_border := false
## Source shader parameters are copied once, including custom art settings.
@export var source_material: ShaderMaterial = preload("../snow meshes/snow-shader-material.tres"):
	set(value):
		source_material = value
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_material()
## Upper bound on quadtree splits. Mesh quality caps depth at 3, 4 or 5. Zero gives a single rectangular snippet.
@export_range(0, 7) var levels := 4
## Blend toward parent triangles with camera distance before the tree swaps meshes.
@export var geomorph := true
## Use projected LOD, smooth vertex normals, and coarse shadows without a launch override.
@export var optimized_rendering := false
## Positive enables resident grids. Only experimental irregular LOD uses this
## as a strict screen target. Zero selects the legacy grazing profile.
## Change in the Remote Inspector while the game is running to compare densities.
@export_range(0.0, 1.0, 0.000001) var adaptive_vertices_per_pixel := 0.0
## Discouraged on disturbed snow. Independent X/Z changes can move crater rims.
@export var experimental_irregular_lod := false
## Collapse regular dyadic grids onto their parent before sampling the atlas.
@export var regular_geomorph := true
## Fade packed-crystal relief from 8 to 16 metres. Retain the broader ice glow.
@export var fade_distant_crystals := true
## Transition ends here in metres at the finest level. LOD Aggressiveness scales coarser rings.
const REGULAR_MORPH_END := 6.0
var last_regular_morph := false
var last_crystal_fade := false
## Regular intervals per patch before the atlas cap. Each split halves spacing.
@export_enum("16:16", "32:32", "64:64", "128:128", "256:256") var regular_intervals: int = 64
var previous_regular_intervals := -1
## Regular linear grid density falls as distance raised to this power. One doubles
## the range per level. Larger values coarsen sooner beyond the first ring.
@export_range(0.75, 2.0, 0.05) var lod_aggressiveness := 1.25
var regular_step := 0.0
var regular_ranges := PackedFloat32Array()
## Irregular mode only. Keep the full target out to this camera distance in metres.
@export_range(0.0, 256.0, 0.1, "or_greater") var adaptive_density_falloff_start := 4.0
## Reach the minimum here in metres. End <= start disables distance scaling.
@export_range(0.0, 512.0, 0.1, "or_greater") var adaptive_density_falloff_end := 0.0
## Far vertices per internal pixel, capped at the near target before grid rounding.
@export_range(0.0, 1.0, 0.000001) var adaptive_minimum_density := 0.015625
var adaptive_distance_settings := Vector3.ZERO
## Adaptive meshes use normalized dimensions. The shader expands them to each patch.
const GRID_AXES: Array[int] = [1, 2, 3, 4, 5, 6, 8, 10, 13, 16, 20, 25, 32, 40, 51, 64, 81, 102, 128, 161, 203, 256, 323, 406, 512]
## Share normalized grids across fields with matching lightmap layouts.
## Weak references release the library when the last field is freed.
static var grid_libraries: Dictionary[bool, WeakRef] = {}
var grid_library: GridLibrary

## Immutable once uploaded. Shader parameters supply each patch's world size.
class GridLibrary extends RefCounted:
	var meshes: Dictionary[Vector2i, PlaneMesh] = {}

	func _init(lightmapped: bool) -> void:
		for x in GRID_AXES:
			for z in GRID_AXES:
				var mesh := PlaneMesh.new()
				mesh.size = Vector2.ONE
				mesh.subdivide_width = x - 1
				mesh.subdivide_depth = z - 1
				if lightmapped:
					mesh.uv2_padding = 0.0
					mesh.add_uv2 = true
				mesh.get_rid()
				meshes[Vector2i(x, z)] = mesh

var adaptive_camera_transform := Transform3D()
var adaptive_projection := Projection()
var adaptive_target := -1.0
var adaptive_scale := -1.0
var adaptive_viewport_size := Vector2.ZERO
var adaptive_frustum: Array[Plane] = []
var adaptive_frustum_inside := Vector3.ZERO

## Intervals per leaf, shared by every depth so parent grids align exactly.
var segments := Vector2i.ZERO
const INTERVALS_PER_TILE := [32, 64, 128]
const LAST_LOD := 5
const QUALITY_DEPTH := [3, 4, 5]
var tree_depth := 0
var root_lod := -1
## Experimental screen error threshold in internal pixels. Zero uses distance LOD.
var prototype_error_px := 0.0
## Experimental maximum camera-to-patch distance for snow casters, in metres.
var prototype_shadow_range := 0.0
var prototype_coarse_shadows := false
var prototype_simple_caster := false
## Keep the smooth vertex profile within its measured screen-density budget at shallow pitch.
var grazing_density_curve := false
var grazing_curve_pitch := -1.0
var lod_reference_segments := Vector2i.ZERO
var prototype_caster_material: ShaderMaterial
var prototype_shadow_planes: Dictionary[int, PlaneMesh] = {}
var prototype_camera: Camera3D
var prototype_view := Vector3.ZERO
var prototype_splits: Dictionary[Rect2, bool] = {}
var prototype_next_splits: Dictionary[Rect2, bool] = {}

## Select rendering experiments without changing the editable atlas or collision grid.
func configure_rendering_prototype(error_px: float, shadow_range: float, blend_lod: bool, coarse_shadows := false, simple_caster := false) -> void:
	prototype_error_px = maxf(error_px, 0.0)
	prototype_shadow_range = maxf(shadow_range, 0.0)
	geomorph = blend_lod
	prototype_coarse_shadows = coarse_shadows
	prototype_simple_caster = simple_caster
	prototype_splits.clear()
	shadow_setting = -1
	focus = Vector3.INF
	_update_tree()

## Reserve render nodes per depth during loading. Zero grows the pool on demand.
@export_range(0, 64) var prewarm_per_level := 36
## Uniform spacing of collision samples in metres.
@export var spacing := 0.25:
	set(value):
		spacing = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
## Maximum number of intervals along a collision chunk edge.
@export_range(4, 512) var chunk_cells := 48

## Dimensions in intervals. The shared grid includes one extra row and column.
var cells: Vector2i
## Atlas origin and span in normalized UV coordinates.
var region: Rect2
## Live source material shared by all leaves with the same appearance.
var material: ShaderMaterial
## Pooled render nodes in allocation order.
var patches: Array[MeshInstance3D] = []
## One reusable plane per subdivision depth.
var planes: Array[PlaneMesh] = []
## Normalized leaf rectangles in traversal order, used to find coarser neighbours.
var leaves: Array[Rect2] = []
## Number of visible leaves in this traversal.
var visible_count := 0
## Last camera location used to rebuild the tree, in body coordinates.
var focus := Vector3.INF
## Collision resources indexed by integer chunk coordinates.
var shapes: Dictionary[Vector2i, HeightMapShape3D] = {}
## Startup planner shared by the entering surfaces.
const Layout = preload("snow_atlas_layout.gd")
## Group populated before the first child becomes ready, including nested siblings.
const LAYOUT_GROUP := &"_unified_snow_atlas"
## Lock reservations once assigned so later spawns cannot move live snow.
var layout_planned := false
## Actual texels per square metre after fitting and integer rounding.
var effective_density := 0.0
## Failed reservations never submit stamps to another body's pixels.
var allocation_failed := false

var editor_plane: PlaneMesh
var lightmap_instance: RID
var lightmap_rect: Rect2
var lightmap_slice: int

## Build the lightmap surface in geometry so the baker sees the selected height.
func _update_editor_mesh() -> void:
	var size := Vector2(maxf(metres.x, 0.001), maxf(metres.y, 0.001))
	if editor_plane == null:
		editor_plane = PlaneMesh.new()
		editor_plane.add_uv2 = true
		snow_mesh.mesh = editor_plane
		snow_mesh.gi_mode = GeometryInstance3D.GI_MODE_STATIC
		snow_mesh.set_instance_shader_parameter("patch_extent", Vector2.ONE)
		_update_editor_material()
	editor_plane.size = size
	editor_plane.center_offset.y = lightmap_height
	snow_mesh.custom_aabb = AABB(
		Vector3(-size.x * 0.5, lightmap_height, -size.y * 0.5),
		Vector3(size.x, 0, size.y)
	)
	snow_mesh.set_instance_shader_parameter("preview_compression", 1.0 - lightmap_height / SNOW_MAX_HEIGHT)
	snow_mesh.set_instance_shader_parameter("detail_repeats", size / TILE_SIZE)

## Apply the preview material.
func _update_editor_material() -> void:
	editor_plane.material = source_material

## Snap physical size to valid sample spacing.
func _grid_size() -> Vector2:
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0:
		return metres
	return (metres / spacing).round().max(Vector2.ONE) * spacing

## Wait for both exported properties before snapping saved scenes. All siblings
## need their final dimensions before the first _ready plans the atlas.
func _enter_tree() -> void:
	metres = _grid_size()
	if not Engine.is_editor_hint():
		add_to_group(LAYOUT_GROUP)

## Preview the same atlas packing used at startup, without reserving any pixels.
func _print_editor_texture_resolution() -> void:
	if not is_inside_tree():
		return
	var scene := get_tree().edited_scene_root
	var bodies: Array[Node] = [self]
	var tile_name := String(name)
	if scene != null and (scene == self or scene.is_ancestor_of(self)):
		bodies = scene.find_children("*", "", true, false).filter(
			func(body: Node) -> bool: return body.has_method("_print_editor_texture_resolution"))
		if scene.has_method("_print_editor_texture_resolution"):
			bodies.push_front(scene)
		if scene != self:
			tile_name = String(scene.get_path_to(self))
	var side := 4096 if ProjectSettings.get_setting("snow/atlas_resolution", 2048) == 4096 else 2048
	var layout := Layout.plan(bodies, side)
	if not layout.has(self):
		print("[SNOW] %s: tile texture 0 × 0 px (no region fits in the %d × %d atlas)." %
			[tile_name, side, side])
		return
	var rect: Rect2i = layout[self]
	var depth := mini(_leaf_depth(), QUALITY_DEPTH[clampi(mesh_quality, 0, 2)])
	print("[SNOW] %s: tile texture %d × %d px in the %d × %d atlas (editor preview), %s" %
		[tile_name, rect.size.x, rect.size.y, side, side,
		_density_summary(_target_segments(depth), depth, rect.size)])

## Compute binary splits from longest side bounded by levels and LAST_LOD.
func _leaf_depth() -> int:
	var longest_side := maxf(metres.x, metres.y)
	return clampi(ceili(log(longest_side / TILE_SIZE) / log(2.0)), 0, mini(levels, LAST_LOD))

## Format mesh and texture density counting shared vertices once.
func _density_summary(grid: Vector2i, depth: int, texture_size: Vector2i) -> String:
	# Count shared boundaries once, as in the mesh quality targets.
	var area := metres.x * metres.y
	var density := grid.x * grid.y * (1 << (2 * depth)) / area
	var texels := texture_size.x * texture_size.y / area
	return "quadtree depth %d, near mesh %.2f vertices/m², %.2f texels/m² (%.5f:1)" % [depth, density, texels, density / texels]

## Emit geometry diagnostics when enabled.
func _print_mesh_density() -> void:
	if debug_print:
		print("[SNOW] %s: %s" % [get_path(), _density_summary(segments, tree_depth, pixels.size)])

## Assign reservations together. Runtime additions use the unoccupied space.
func _plan_layout(side: int) -> void:
	var bodies := get_tree().get_nodes_in_group(LAYOUT_GROUP)
	var layout := Layout.plan(bodies, side)
	for body in bodies:
		if body.layout_planned:
			continue
		body.layout_planned = true
		if not layout.has(body):
			body.allocation_failed = true
			body.remove_from_group(LAYOUT_GROUP)
			push_error("Cannot fit snow surface %s in %d atlas. Check protected densities and fixed rectangles." % [body.get_path(), side])
			continue
		body.pixels = layout[body]
		body.effective_density = float(body.pixels.get_area()) / (body.metres.x * body.metres.y)
		if body.effective_density + 0.00001 < body.texels_per_square_metre:
			push_warning("Snow %s reduced from %s to %s texels/m²" % [body.get_path(), body.texels_per_square_metre, body.effective_density])

## Validate the reservation before allocating physics or render resources.
func _ready() -> void:
	if Engine.is_editor_hint():
		set_physics_process(false)
		_update_editor_mesh()
		_print_editor_texture_resolution.call_deferred()
		return
	if pending_position.y > -9999:
		global_position = pending_position
	snow_mesh.hide()
	coliision.disabled = true
	set_physics_process(false)
	var side := SnowComputeManager.atlas_resolution
	if not layout_planned:
		_plan_layout(side)
	if allocation_failed:
		return
	for other in SnowSurfaceManager.Tiles:
		if other.get_script() != get_script() or pixels.intersects(other.pixels):
			push_error("Snow rectangle overlaps another surface")
			return
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0 or not (metres / spacing).is_equal_approx((metres / spacing).round()):
		push_error("Snow dimensions must be positive multiples of spacing")
		return
	cells = Vector2i((metres / spacing).round())
	region = Rect2(Vector2(pixels.position) / side, Vector2(pixels.size) / side)
	prepare_UV_local()
	material = source_material
	prepare_material_UV()
	_find_baked_lightmap()
	# Avoid subdividing small snippets into tiny leaves. The depth only controls
	# batching, never the requested number of vertices per metre.
	var max_depth := _leaf_depth()
	tree_depth = mini(max_depth, QUALITY_DEPTH[clampi(mesh_quality, 0, 2)])
	segments = _target_segments()
	_print_mesh_density()
	for level in max_depth + 1:
		var plane := PlaneMesh.new()
		plane.size = metres / (1 << level)
		plane.subdivide_width = segments.x - 1
		plane.subdivide_depth = segments.y - 1
		if lightmap_instance.is_valid():
			plane.uv2_padding = 0.0
			plane.add_uv2 = true
		planes.append(plane)
		pools.append([])
		for i in mini(prewarm_per_level, 1 << (2 * level)):
			pools[level].append(_make_patch(level))
	if not no_collision:
		_build_shapes()
		TMP_CPU_heightmap_reset(0.0)
	SnowSurfaceManager.register_tile(self)
	set_physics_process(true)
	var prototype_mode := OS.get_environment("SNOWBALLING_SNOW_PROTOTYPE")
	match prototype_mode:
		"adaptive":
			configure_rendering_prototype(1.6, 0.0, true)
		"direct":
			configure_rendering_prototype(0.0, 0.0, false)
		"geometry_pixel":
			configure_rendering_prototype(1.6, 0.0, false, true)
		"geometry", "smooth":
			_enable_optimized_rendering()
		"smooth_caster":
			material.set_shader_parameter("prototype_smooth_vertex_normal", true)
			configure_rendering_prototype(1.6, 0.0, false, true, true)
		"box":
			material.set_shader_parameter("prototype_box_gradient", true)
			configure_rendering_prototype(1.6, 0.0, false, true)
		"combined":
			material.set_shader_parameter("prototype_fast_clamp", true)
			material.set_shader_parameter("prototype_filtered_slope", true)
			material.set_shader_parameter("prototype_single_tap_averages", true)
			configure_rendering_prototype(1.6, 26.0, false, true)
		"":
			if optimized_rendering:
				_enable_optimized_rendering()
				
			else:
				_update_tree()
		_:
			_update_tree()

## Keep material switches local to this field, including when scenes share a resource.
func _enable_optimized_rendering() -> void:
	print("ACTIVATING OPTIMIZED RENDERING")
	material = material.duplicate() as ShaderMaterial
	# Compile only the selected experiment. Keep the default shader shared.
	var shading := OS.get_environment("SNOW_SHADING")
	if shading.is_empty() and SnowComputeManager.experimental_optimizations_enabled():
		shading = "all"
	if shading in ["cache", "relief", "screen", "all"]:
		var variant := Shader.new()
		variant.code = ("#define TEST_CACHE\n#define TEST_SCREEN\n" if shading == "all" else "#define TEST_" + shading.to_upper() + "\n") + material.shader.code
		material.shader = variant
		if shading in ["cache", "all"]:
			material.set_shader_parameter("cached_slopes", SnowComputeManager.slope_texture)
	_cache_snow_bounds()
	material.set_shader_parameter("prototype_smooth_vertex_normal", true)
	for patch in patches:
		patch.material_override = material
	grazing_density_curve = true
	if adaptive_vertices_per_pixel > 0.0:
		_prepare_grids()
	configure_rendering_prototype(1.6, 0.0, false, true)

## Find the saved assignment for the editor mesh in the enclosing bake scopes.
func _find_baked_lightmap() -> void:
	var scope: Node = self
	while scope != null:
		for child in scope.get_children():
			var gi := child as LightmapGI
			if gi == null or gi.light_data == null:
				continue
			# Godot serializes each user as path, atlas rectangle, slice and sub-instance.
			var users: Array = gi.light_data.get("user_data")
			var mesh_path := gi.get_path_to(snow_mesh)
			for index in range(0, users.size(), 4):
				if users[index] != mesh_path or users[index + 3] != -1:
					continue
				var baked_plane := PlaneMesh.new()
				baked_plane.size = metres
				baked_plane.add_uv2 = true
				# PlaneMesh's first corner has UV (1, 1). Its UV2 includes bake padding.
				var uv2: PackedVector2Array = baked_plane.get_mesh_arrays()[Mesh.ARRAY_TEX_UV2]
				lightmap_instance = gi.get_instance()
				lightmap_rect = Rect2(users[index + 1])
				lightmap_rect.size *= uv2[0]
				lightmap_slice = users[index + 2]
				return
		scope = scope.get_parent()

## Chunk overlap already handles all boundaries.
func _on_all_tiles_ready() -> void:
	pass

## Reuse the body for raycasts while giving each chunk an independently writable shape.
func _build_shapes() -> void:
	var bounds := Rect2i(Vector2i.ZERO, cells + Vector2i.ONE)
	if snap_border:
		bounds = bounds.grow(-1)
	for z in range(0, cells.y, chunk_cells):
		for x in range(0, cells.x, chunk_cells):
			var origin := Vector2i(x, z)
			var size := (cells - origin).min(Vector2i.ONE * chunk_cells)
			var shape := HeightMapShape3D.new()
			# Jolt falls back to a triangle mesh for rectangular or tiny maps.
			# Anchor the first sample and pad only toward positive X/Z.
			var side_cells := maxi(3, maxi(size.x, size.y))
			shape.map_width = side_cells + 1
			shape.map_depth = side_cells + 1
			var node := CollisionShape3D.new()
			node.shape = shape
			node.scale = Vector3.ONE * spacing
			var center := (Vector2(origin) + Vector2.ONE * side_cells * 0.5) * spacing - metres * 0.5
			node.position = Vector3(center.x, 0, center.y)
			add_child(node)
			shapes[origin / chunk_cells] = shape
			chunks[origin / chunk_cells] = Batch.Chunk.new(origin, size + Vector2i.ONE, bounds, SNOW_MAX_HEIGHT / spacing)

## Independent height storage and worker implementation.
const Batch = preload("snow_chunk_batch.gd")
## Stable chunk coordinates map to persistent sample buffers.
var chunks: Dictionary[Vector2i, Batch.Chunk] = {}
## Chunks currently being evaluated.
var batch: Batch
## WorkerThreadPool handle, or -1 when no group is running.
var group_id := -1
## Latest worker results waiting for their turn on the main thread.
var pending_shapes: Dictionary[Vector2i, bool] = {}
## Only the submitted prefix belongs to the running worker batch.
var submitted := 0
## Hints are short-lived. Only pending_shapes owns the publication backlog.
var scoop_hints: Dictionary[Vector2i, bool] = {}
var last_upload: Dictionary[Vector2i, int] = {}
var upload_turn := 0
const BACKGROUND_INTERVAL := 8

## A reset is a barrier. Discard old results before replacing all buffers.
func TMP_CPU_heightmap_reset(value: float) -> void:
	_reset_surface(value, PackedFloat32Array())

## A single compression grid drives both collision vertices and atlas texels.
func initialize_drifts(noise: FastNoiseLite, compression: float, amplitude: float, atlas: Image,
		pitch: float = 5.0, strength: float = 0.0, wavelength: float = 2.8, waves: float = 0.0) -> void:
	var grid := cells + Vector2i.ONE
	var samples := PackedFloat32Array()
	samples.resize(grid.x * grid.y)
	var start := Vector2(global_position.x, global_position.z) - metres * 0.5
	# Rotate into wind coordinates. Independent, low-frequency bends keep
	# neighbouring crests related without repeating a fixed wavelength.
	# Vary the characteristic scales a little per host seed. Keep the RNG
	# local so surface order and unrelated gameplay draws cannot affect snow.
	var variation := RandomNumberGenerator.new()
	variation.seed = noise.seed ^ 0x213af
	pitch *= variation.randf_range(0.94, 1.06)
	wavelength *= variation.randf_range(0.94, 1.06)
	var wind := Vector2.from_angle((noise.seed % 360) * TAU / 360.0)
	var crosswind := wind.orthogonal()
	var terrain := FastNoiseLite.new()
	terrain.seed = noise.seed ^ 0x5a731
	terrain.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	terrain.frequency = 1.0
	terrain.fractal_type = FastNoiseLite.FRACTAL_NONE
	var elevation := global_position.y
	for z in grid.y:
		for x in grid.x:
			var point := start + Vector2(x, z) * spacing
			var detail := noise.get_noise_3d(point.x, elevation, point.y)
			var u := point.dot(wind)
			var v := point.dot(crosswind)
			var bend := terrain.get_noise_3d(u / 9.0, v / 9.0, elevation + 31.7)
			# Smooth regional offsets change spacing without seams or stretching
			# the pattern farther from the world origin.
			var patch := terrain.get_noise_3d(u / 13.0, v / 17.0, elevation + 56.3)
			var drift := detail
			if strength > 0.0:
				# Continuous lobes can join, split and cross any former cell boundary.
				var broad := terrain.get_noise_3d(u / pitch + bend * 0.32,
						v / (pitch * 1.27) + detail * 0.13 + patch * 0.12, elevation)
				var relief := tanh(broad * (1.85 + 0.22 * patch))
				drift = lerpf(detail, relief, strength * 0.74)
			if waves > 0.0:
				# Stretched noise produces wind streaks of varying length and width.
				var ridge := terrain.get_noise_3d(u / wavelength + bend * 0.65 - patch * 0.15,
						v / (wavelength * 3.2), elevation + 83.1)
				ridge *= 1.0 + 0.14 * (1.0 - ridge * ridge)
				drift = lerpf(drift, ridge, clampf(waves * (1.0 + 0.12 * patch), 0.0, 1.0))
			samples[z * grid.x + x] = compression - amplitude * clampf(drift, -1.0, 1.0)
	_reset_surface(compression, samples)
	var image := Image.create_from_data(grid.x, grid.y, false, Image.FORMAT_RF, samples.to_byte_array())
	# Grid endpoints are vertices. Crop the extra half-cell at each edge.
	var margin := Vector2i((Vector2(pixels.size) / Vector2(cells) * 0.5).round())
	var extent := pixels.size + margin * 2
	image.resize(extent.x, extent.y, Image.INTERPOLATE_BILINEAR)
	atlas.blit_rect(image, Rect2i(margin, pixels.size), pixels.position)

## Join prior work before replacing chunk baselines and initial samples.
func _reset_surface(value: float, samples: PackedFloat32Array) -> void:
	_join(false)
	snow_map_CPU = PackedFloat32Array()
	queued_events.clear()
	last_upload.clear()
	upload_turn = 0
	pending_shapes.clear()
	scoop_hints.clear()
	pending_blizzard_accumulation = 0.0
	for key in chunks:
		var chunk := chunks[key]
		chunk.reset(value)
		if not samples.is_empty():
			chunk.terrain.resize(chunk.size.x * chunk.size.y)
			# Track the lowest starting height for the weather saturation test.
			chunk.baseline = chunk.ceiling
			for z in chunk.size.y:
				var row := (chunk.origin.y + z) * (cells.x + 1) + chunk.origin.x
				for x in chunk.size.x:
					var height := chunk.ceiling * (1.0 - samples[row + x])
					chunk.terrain[z * chunk.size.x + x] = height
					chunk.baseline = minf(chunk.baseline, height)
			chunk.refillable = chunk.baseline < chunk.ceiling
		_upload_heights(key)
	collisions_changed = false
	CPU_important_update = false

## Collect only finished jobs during gameplay.
func _physics_process(delta: float) -> void:
	ticks += 1
	if group_id >= 0 and WorkerThreadPool.is_group_task_completed(group_id):
		_join()
	if SnowSurfaceManager.blizzard_active and not no_collision:
		pending_blizzard_accumulation += SnowSurfaceManager.blizzard_accumulation_rate * delta * SNOW_MAX_HEIGHT
	if CPU_important_update:
		CPU_collision_update()
	elif ticks % maxi(1, collision_update_ratio) == 0 and group_id < 0:
		_dispatch()
		# Separate dispatch and shape rebuilds unless every tick is a dispatch.
		if collision_update_ratio <= 1:
			_publish_background_shapes()
	else:
		_publish_background_shapes()
	if ticks % 6 == 0:
		_update_tree()

## Prepare all normalized meshes during loading or on first debug opt-in.
func _prepare_grids() -> void:
	var lightmapped := lightmap_instance.is_valid()
	if grid_libraries.has(lightmapped):
		grid_library = grid_libraries[lightmapped].get_ref() as GridLibrary
	if not grid_library:
		grid_library = GridLibrary.new(lightmapped)
		grid_libraries[lightmapped] = weakref(grid_library)

## Store weather in event order so it cannot refill a subsequent footprint early.
func _apply_weather() -> void:
	if pending_blizzard_accumulation > 0.0:
		queued_events.append({&"weather": pending_blizzard_accumulation / spacing})
		pending_blizzard_accumulation = 0.0

## Route one ordered event to each overlapping chunk, including shared edges.
func _dispatch() -> void:
	_apply_weather()
	if queued_events.is_empty():
		return
	batch = Batch.new()
	submitted = queued_events.size()
	var inputs: Dictionary[Vector2i, Batch.Chunk] = {}
	# Fold weather only until a chunk receives its first stamp. From then
	# on, the worker must see every refill in order between stamps.
	var weather := 0.0
	for i in submitted:
		var event := queued_events[i]
		var operation := _chunk_event(event)
		if operation.z == 0.0:
			weather += operation.w
			for active_chunk in batch.work:
				active_chunk.events.append(operation)
			continue
		var bounds: Rect2i = event.bounds
		var first := _first_chunk(bounds)
		var last := _last_chunk(bounds)
		for z in range(first.y, last.y + 1):
			for x in range(first.x, last.x + 1):
				var key := Vector2i(x, z)
				if not inputs.has(key):
					var copy := chunks[key].snapshot()
					if weather > 0.0:
						copy.snow(weather)
					inputs[key] = copy
					batch.work.append(copy)
				inputs[key].events.append(operation)
	if weather > 0.0:
		for key in chunks:
			if not inputs.has(key) and chunks[key].refillable:
				chunks[key].snow(weather)
				pending_shapes[key] = true
	var count := batch.work.size()
	if use_thread and count > 1:
		group_id = WorkerThreadPool.add_group_task(batch.run, count, mini(4, count), false, "Snow chunks")
	else:
		for i in count:
			batch.run(i)
		_join()

## Include the preceding chunk at shared starting edges.
func _first_chunk(bounds: Rect2i) -> Vector2i:
	return (bounds.position - Vector2i.ONE).max(Vector2i.ZERO) / chunk_cells

## Clamp the ending chunk to field cells.
func _last_chunk(bounds: Rect2i) -> Vector2i:
	return bounds.end.min(cells - Vector2i.ONE) / chunk_cells

## Translate weather and radial events into chunk work.
func _chunk_event(event: Dictionary) -> Vector4:
	if event.has(&"weather"):
		return Vector4(0, 0, 0, event.weather)
	return event.stamp

## A ray is a scheduling hint only. Never wait for workers or replay edits here.
func prioritize_scoop(world_point: Vector3) -> void:
	_mark_nearby(world_point, spacing, scoop_hints)

## Join before accessing buffers. Only the main thread modifies physics resources.
func _join(publish: bool = true) -> void:
	if not batch:
		return
	if group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(group_id)
		group_id = -1
	if publish:
		snow_map_CPU = PackedFloat32Array()
		for chunk in batch.work:
			var key := chunk.origin / chunk_cells
			chunks[key] = chunk
			if chunk.changed:
				pending_shapes[key] = true
	queued_events = queued_events.slice(submitted)
	submitted = 0
	batch = null
	collisions_changed = not queued_events.is_empty()

## NaN samples are holes. Keep worker data and gameplay bounds unpadded.
func _upload_heights(key: Vector2i) -> void:
	var shape := shapes[key]
	var side := shape.map_width
	var chunk := chunks[key]
	var samples := chunk.collision_heights()
	var width := chunk.size.x
	if width < side:
		var padded := PackedFloat32Array()
		var holes := PackedFloat32Array()
		holes.resize(side - width)
		holes.fill(NAN)
		for row in chunk.size.y:
			padded.append_array(samples.slice(row * width, (row + 1) * width))
			padded.append_array(holes)
		samples = padded
	if chunk.size.y < side:
		var tail := PackedFloat32Array()
		tail.resize(side * (side - chunk.size.y))
		tail.fill(NAN)
		samples.append_array(tail)
	shape.map_data = samples

## Upload a shape and update publication tracking.
func _publish_shape(key: Vector2i) -> void:
	_upload_heights(key)
	pending_shapes.erase(key)
	snow_map_CPU = PackedFloat32Array()

## Include both sides of seams without clamping off-field actors onto edge chunks.
func _mark_nearby(world_point: Vector3, radius: float, keys: Dictionary[Vector2i, bool]) -> void:
	var local := to_local(world_point)
	var point := Vector2(local.x, local.z) + metres * 0.5
	var extent := Vector2.ONE * radius
	var side := spacing * chunk_cells
	var first := Vector2i(((point - extent) / side).floor())
	var last := Vector2i(((point + extent) / side).floor())
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var key := Vector2i(x, z)
			if chunks.has(key):
				keys[key] = true

## Gather a bounded neighbourhood per actor instead of ranking the whole field.
## The server resolves all snowball hits. Clients predict only their own throws.
func _publish_background_shapes() -> void:
	if pending_shapes.is_empty():
		scoop_hints.clear()
		return
	upload_turn += 1
	var server := multiplayer.has_multiplayer_peer() and multiplayer.is_server() and not multiplayer.multiplayer_peer is OfflineMultiplayerPeer
	var nearby := scoop_hints
	for actor in get_tree().get_nodes_in_group(&"snow_collision_focus"):
		if not actor is Node3D or not actor.is_inside_tree():
			continue
		if not actor.is_multiplayer_authority() and not server:
			continue
		var point: Vector3 = actor.global_position
		_mark_nearby(point, 0.75, nearby)
		if actor is RigidBody3D:
			_mark_nearby(point + actor.linear_velocity * 0.1, 0.75, nearby)
		elif actor is CharacterBody3D:
			_mark_nearby(point + actor.velocity * 0.1, 0.75, nearby)

	# Dictionary insertion order makes the oldest outstanding key the next
	# background upload. Coalescing an edit never moves it to the back.
	var budget := 2 if server and nearby.size() > 1 else 1
	for slot in budget:
		if pending_shapes.is_empty():
			break
		var best := Vector2i(-1, -1)
		var oldest := upload_turn + 1
		if slot != 0 or upload_turn % BACKGROUND_INTERVAL != 0:
			for key in nearby:
				if pending_shapes.has(key):
					var previous: int = last_upload.get(key, -1)
					if previous < oldest:
						best = key
						oldest = previous
		if best.x < 0:
			# Spend at most one spare slot on distant terrain.
			if slot > 0:
				break
			best = pending_shapes.find_key(true)
		_publish_shape(best)
		last_upload[best] = upload_turn
	scoop_hints.clear()

## Build a metre snapshot only for legacy readers. Gameplay reads collision shapes.
func _chunk_snapshot() -> PackedFloat32Array:
	var result := PackedFloat32Array()
	var pitch := cells.x + 1
	result.resize(pitch * (cells.y + 1))
	for key in chunks:
		var chunk := chunks[key]
		var published := shapes[key].map_data
		var stride := shapes[key].map_width
		var width := chunk.size.x
		for z in chunk.size.y:
			var row: int = (chunk.origin.y + z) * pitch + chunk.origin.x
			for x in width:
				result[row + x] = published[z * stride + x] * spacing
	return result

## Ensure worker references cannot outlive this layout.
func _exit_tree() -> void:
	if Engine.is_editor_hint():
		return
	_join(false)
	super._exit_tree()

## Map world X/Z to the entire body, independent of the current render tree.
func world_to_tile_uv(world_position: Vector3) -> Vector2:
	var point := to_local(world_position)
	return Vector2(point.x, point.z) / metres + Vector2.ONE * 0.5

## Convert body UV to normalized texture coordinates.
func local_to_atlas_uv(local_UV: Vector2) -> Vector2:
	return region.position + local_UV * region.size

## Preserve the public diameter convention and constrain writes to this reservation.
func GPU_snow_compression_event(local_uv: Vector2, radius: float, depth: float = 1.0, use_accumulate: bool = false) -> Error:
	if allocation_failed:
		return ERR_UNCONFIGURED
	SnowComputeManager.request_region_stamp(local_to_atlas_uv(local_uv), region.size * (0.5 * radius) / metres, depth, int(use_accumulate), pixels)
	return OK

## Footsteps follow foot height and keep their original compression limit.
func on_player_step(world_position: Vector3, collision_height: float = -999.0, visualonly: bool = false, _do_not_rpc: bool = false) -> void:
	_stamp_player_contact(world_position, collision_height, 0.7, 0.4, visualonly, 0.0)

## Apply the broader movement footprint.
func on_player_move(world_position: Vector3, collision_height: float = -999, visualonly: bool = false, disable_limit: bool = false, _do_not_rpc: bool = false) -> void:
	# The broad movement stamp targets half a metre above the player's feet.
	_stamp_player_contact(world_position, collision_height, 1.7, 0.85 if disable_limit else 0.5, visualonly, 0.5)

## Choose visual-only or normal contact processing.
func _stamp_player_contact(world_position: Vector3, collision_height: float, diameter: float, max_depth: float, visualonly: bool, height_offset: float) -> void:
	var mode := eventmodes.visual if visualonly else eventmodes.normal
	if collision_height == -999.0:
		on_compression_event(world_position, max_depth, diameter, mode, true, true)
	else:
		_stamp_to_height(world_position, collision_height + height_offset, diameter, mode, true, max_depth)

## Convert a world-space contact elevation to local height.
func _local_height_at(world_position: Vector3, world_height: float) -> float:
	return to_local(Vector3(world_position.x, world_height, world_position.z)).y

## Convert the requested surface height directly to compression.
@rpc("any_peer", "call_local", "reliable")
func on_compression_event_auto_depth(world_position: Vector3, collision_height: float, radius: float, mode: eventmodes = eventmodes.normal, disable_propagate: bool = false, _do_not_rpc: bool = false) -> void:
	_stamp_to_height(world_position, collision_height, radius, mode, disable_propagate)

## Convert the event's lowest point to a target against the fixed snow base.
## Unified callers already own replication. Skip the inherited legacy tile-ID relay.
func _stamp_to_height(world_position: Vector3, world_height: float, diameter: float, mode: eventmodes, disable_propagate: bool, max_depth: float = 1.0) -> void:
	var height := _local_height_at(world_position, world_height)
	var depth := clampf(1.0 - height / SNOW_MAX_HEIGHT, 0.0, max_depth)
	if depth > 0.0:
		on_compression_event(world_position, depth, diameter, mode, disable_propagate, true)

## Integrate the storm rate once for both representations.
func on_accumulate_event(world_position: Vector3, radius: float, accumulation_intensity: float = 0.005, visualonly: bool = false, _is_large_event: bool = false, _do_not_rpc: bool = false) -> void:
	# Match the original collision refill strength on both the visible and physical snow.
	var amount := maxf(0.0, accumulation_intensity * get_physics_process_delta_time() * 2.55)
	var uv := world_to_tile_uv(world_position)
	GPU_snow_accumulation_event(uv, radius, amount)
	if not visualonly:
		CPU_queue_event_radial(uv, radius, amount, world_position, true, true)

## Auto depth supplies a world-space bottom. A normalized blast depth also caps compression.
func on_explosion(world_position: Vector3, radius: float, depth: float, autodepth: bool = false, _do_not_rpc: bool = false) -> void:
	if autodepth:
		on_compression_event_auto_depth(world_position, depth, radius)
	elif depth > 0.0:
		_stamp_to_height(world_position, world_position.y - depth * SNOW_MAX_HEIGHT, radius, eventmodes.normal, true, minf(depth, 1.0))

## Evaluate the compute shader's radial profile directly at collision vertices.
## The inherited event API supplies normalized depth and diameter in metres.
func CPU_queue_event_radial(local_uv: Vector2, radius: float, depth: float, _global_pos: Vector3 = Vector3.ZERO, _disable_propagate: bool = false, accumulate: bool = false) -> void:
	_queue_stamp(local_uv, radius, depth, accumulate)

## Direct legacy stamps return inclusive sample bounds. A negative size means no change.
func CPU_snow_compression_event_radial(local_uv: Vector2, radius: float, depth: float, accumulate: bool = false) -> Rect2i:
	var bounds := _queue_stamp(local_uv, radius, depth, accumulate)
	CPU_collision_update()
	return bounds

## Keep the legacy event keys alongside precomputed grid coordinates for routing.
func _queue_stamp(local_uv: Vector2, radius: float, depth: float, accumulate: bool) -> Rect2i:
	var empty := Rect2i(0, 0, -1, -1)
	if allocation_failed or no_collision or radius <= 0 or depth <= 0:
		return empty
	_apply_weather()
	var center := local_uv * Vector2(cells)
	var reach := radius * 0.5 / spacing
	var first := Vector2i((center - Vector2.ONE * reach).ceil()).max(Vector2i.ZERO)
	var last := Vector2i((center + Vector2.ONE * reach).floor()).min(cells)
	if first.x > last.x or first.y > last.y:
		return empty
	var bounds := Rect2i(first, last - first)
	var stamp := Vector4(center.x, center.y, reach, -depth if accumulate else depth)
	queued_events.append({&"local_uv": local_uv, &"radius": radius, &"depth": depth,
			&"accumulate": accumulate, &"stamp": stamp, &"bounds": bounds})
	collisions_changed = true
	return bounds

## Prevent legacy jobs from downsampling the chunked field.
func uses_chunk_collisions() -> bool:
	return true

## Legacy rectangular query used by SnowSurfaceManager.
func surface_half_extents() -> Vector2:
	return metres * 0.5

## The old radius argument denotes a diameter along both axes.
func exceeds_current_tile(radius: float, local_uv: Vector2) -> bool:
	var edge := local_uv.min(Vector2.ONE - local_uv) * metres
	return minf(edge.x, edge.y) < radius * 0.5

## Compatibility setup hooks keep the validated region and chunk layout intact.
func prepare_UV_local() -> void:
	UV_position = region.position

## Refresh the shared texture without replacing customized materials.
func prepare_material_UV() -> void:
	if material:
		material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
	if prototype_caster_material:
		prototype_caster_material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)

## Unified surfaces never propagate to another reservation.
func prepare_neighbors() -> void:
	snow_tile_neightbors.clear()

## The inherited fixed-size shape must remain disabled.
func prepare_collisions() -> void:
	coliision.disabled = true

## Legacy initialization requests full snow on the configured grid.
func prepare_CPU_heightmaps() -> void:
	TMP_CPU_heightmap_reset(0.0)

## The unified grid already has collision resolution. Publish pending edits directly.
func CPU_heightmap_create_low_synchronous() -> void:
	CPU_collision_update()

## Legacy callers may request a rebuild for another body.
func CPU_heightmap_create_low(user: Snow_Tile) -> void:
	user.CPU_heightmap_create_low_synchronous()

## Publish edits without touching the old 13 by 13 shape.
func CPU_collision_update() -> void:
	_join()
	_dispatch()
	_join()
	for key in pending_shapes.keys():
		_publish_shape(key)
	scoop_hints.clear()
	CPU_important_update = false

## Explicit weather requests bypass the cadence.
func CPU_force_blizzard_collisions_update() -> void:
	CPU_collision_update()

## The legacy worker's live grid is now the sole authoritative metre grid.
func CPU_snow_accumulation_event_blizzard_flush(_snow_map: PackedFloat32Array) -> PackedFloat32Array:
	CPU_collision_update()
	return snow_map_CPU

## Accept direct neighbour calls without applying the legacy seam multiplier.
func CPU_neighbor_queue_event(local_uv: Vector2, radius: float, depth: float, global_pos: Vector3, accumulate: bool) -> void:
	CPU_queue_event_radial(local_uv, radius, depth, global_pos, true, accumulate)

## Preserve the original spelling and avoid the old six-metre center-distance cutoff.
func _on_neightbor_request_compression(world_position: Vector3, depth: float, radius: float, accumulate: bool) -> void:
	CPU_neighbor_queue_event(world_to_tile_uv(world_position), radius, depth, world_position, accumulate)

## Preserve the misspelled stormball entry point used by both projectiles.
func on_accumulative_exposion(world_position: Vector3, radius: float, accumulation_intensity: float, _autodepth: bool = false, _do_not_rpc: bool = false) -> void:
	on_accumulate_event(world_position, radius, accumulation_intensity, false, true)

## Also expose the corrected spelling for new callers.
func on_accumulative_explosion(world_position: Vector3, radius: float, accumulation_intensity: float, autodepth: bool = false) -> void:
	on_accumulative_exposion(world_position, radius, accumulation_intensity, autodepth)

## Visible rectangles retain their nodes across splits elsewhere in the tree.
var active: Dictionary[Rect2, MeshInstance3D] = {}
## Retired nodes remain bound to the plane of their depth for later reuse.
var pools: Array[Array] = []
## The next partition maps each normalized rectangle to its subdivision depth.
var partition: Dictionary[Rect2, int] = {}
## Last uploaded coarse-edge steps for surviving patches.
var seams: Dictionary[Rect2, Vector4] = {}
## Detect changes from the game's graphics settings even with a stationary camera.
var shadow_setting := -1

## Match the original 6 m grids at 1080p. Round each axis to an even
## interval count so adjacent fine leaves meet at a parent vertex.
static func leaf_segments(size_m: Vector2, height_px: float, quality: int) -> Vector2i:
	var density: float = INTERVALS_PER_TILE[clampi(quality, 0, 2)] * height_px / (1080.0 * TILE_SIZE)
	return Vector2i((size_m * (density * 0.5)).round().max(Vector2.ONE)) * 2

## Use scaled viewport height and dimensions at the requested depth.
func _target_segments(lod: int = tree_depth, apply_grazing_curve := true) -> Vector2i:
	var vp := get_viewport()
	var height := vp.get_texture().get_height() * vp.scaling_3d_scale
	if apply_grazing_curve and grazing_density_curve and grazing_curve_pitch >= 0.0:
		# Keep the overhead density. Foreshortened snow can use wider grid spacing.
		height *= lerpf(0.53, 1.0, smoothstep(0.04, 0.74, grazing_curve_pitch))
	var counts := leaf_segments(metres / (1 << lod), height, mesh_quality)
	var max_depth := mini(planes.size() - 1, QUALITY_DEPTH[clampi(mesh_quality, 0, 2)]) if not planes.is_empty() else tree_depth
	if prototype_error_px > 0.0 and lod <= max_depth:
		# A fine edge can meet any ancestor. Keep every possible stride integral.
		var alignment := 1 << max_depth
		counts = Vector2i((Vector2(counts) / alignment).round().max(Vector2.ONE)) * alignment
	return counts

## Recompute tree depth and plane subdivisions when density changes.
func _refresh_segments() -> void:
	var depth := mini(planes.size() - 1, QUALITY_DEPTH[clampi(mesh_quality, 0, 2)])
	var target := _target_segments(depth)
	# Keep the patch partition stable when the pitch curve changes mesh density.
	# Otherwise the error estimate can refine more patches and offset the coarser grids.
	lod_reference_segments = _target_segments(depth, false) if grazing_density_curve else target
	if target == segments and depth == tree_depth:
		return
	tree_depth = depth
	root_lod = -1
	segments = target
	_print_mesh_density()
	for plane in planes:
		plane.subdivide_width = segments.x - 1
		plane.subdivide_depth = segments.y - 1
	for patch in patches:
		if adaptive_target <= 0.0:
			patch.set_instance_shader_parameter("patch_segments", Vector2(segments))

## Small fields run out of quadtree depths sooner. Once the whole field
## is a single patch, continue the same distance ladder on its plane.
func _update_root_lod(target: Vector3) -> void:
	var gap := (Vector2(target.x, target.z).abs() - metres * 0.5).max(Vector2.ZERO)
	var distance_sq := gap.length_squared() + target.y * target.y
	var lod := tree_depth
	while lod < LAST_LOD and distance_sq >= LOD_1_DIST * (1 << (2 * lod)):
		lod += 1
	if lod == root_lod:
		return
	root_lod = lod
	var counts := _target_segments(lod)
	planes[0].subdivide_width = counts.x - 1
	planes[0].subdivide_depth = counts.y - 1

## The nearest split is always 8 m, regardless of the body's extent.
func _root_distance() -> float:
	return sqrt(LOD_1_DIST) * 0.5 * (1 << tree_depth)

## Legacy request to refresh the current camera's partition and shadows.
func LOD_mesh_update() -> void:
	_update_tree()

## Keep unchanged nodes and only submit changed seams when the partition changes.
func _update_tree() -> void:
	var camera := get_viewport().get_camera_3d()
	var adaptive_requested := optimized_rendering and OS.get_environment("SNOWBALLING_SNOW_PROTOTYPE").is_empty()
	var adaptive := adaptive_requested and adaptive_vertices_per_pixel > 0.0 and camera != null
	var density_changed := adaptive_target != (adaptive_vertices_per_pixel if adaptive else 0.0)
	var regular := adaptive and not experimental_irregular_lod
	var morph := regular and regular_geomorph
	var morph_changed := morph != last_regular_morph
	if regular:
		var ratio := pow(2.0, 1.0 / clampf(lod_aggressiveness, 0.75, 2.0))
		if ratio != regular_step or regular_ranges.size() != tree_depth + 1:
			regular_step = ratio
			regular_ranges.resize(tree_depth + 1)
			regular_ranges[0] = REGULAR_MORPH_END
			for i in range(1, tree_depth + 1):
				regular_ranges[i] = regular_ranges[i - 1] * ratio
			material.set_shader_parameter("regular_step", ratio)
			prototype_splits.clear()
			morph_changed = true
	last_regular_morph = morph
	if adaptive_requested and last_crystal_fade != fade_distant_crystals:
		material.set_shader_parameter("fade_distant_crystals", fade_distant_crystals)
		last_crystal_fade = fade_distant_crystals
	var intervals := regular_intervals if regular else 0
	density_changed = density_changed or previous_regular_intervals != intervals
	previous_regular_intervals = intervals
	var adaptive_changed := density_changed
	if adaptive and not regular:
		var settings := Vector3(adaptive_density_falloff_start, adaptive_density_falloff_end, adaptive_minimum_density)
		if settings != adaptive_distance_settings:
			adaptive_distance_settings = settings
			density_changed = true
		var pose := camera.global_transform
		var projection := camera.get_camera_projection()
		var scale_px := get_viewport().scaling_3d_scale
		var viewport_size := get_viewport().get_visible_rect().size * scale_px
		adaptive_changed = (density_changed or adaptive_projection != projection or adaptive_viewport_size != viewport_size
			or adaptive_camera_transform.origin.distance_squared_to(pose.origin) > 0.0144
			or adaptive_camera_transform.basis.z.dot(pose.basis.z) < 0.99985
			or adaptive_camera_transform.basis.y.dot(pose.basis.y) < 0.99985)
		if adaptive_changed:
			adaptive_camera_transform = pose
			adaptive_projection = projection
			adaptive_scale = scale_px
			adaptive_viewport_size = viewport_size
			adaptive_frustum = camera.get_frustum()
			adaptive_frustum_inside = pose.origin - pose.basis.z * (camera.near + camera.far) * 0.5
	adaptive_target = adaptive_vertices_per_pixel if adaptive else 0.0
	if density_changed and not adaptive:
		root_lod = -1
		for rect in leaves:
			var patch := active[rect]
			var level := partition[rect]
			patch.mesh = planes[level]
			var grid := Vector2(segments)
			patch.set_instance_shader_parameter("patch_segments", grid)
			patch.set_instance_shader_parameter("edge_strides", seams[rect])
	if grazing_density_curve:
		var down := 1.0
		if camera and camera.projection == Camera3D.PROJECTION_PERSPECTIVE:
			down = maxf(camera.global_basis.z.dot(global_basis.y.normalized()), 0.0)
		# Adaptive grids already account for pitch. Keep fallback and caster
		# meshes at a fixed shallow angle so turns never resize shared planes.
		if adaptive:
			grazing_curve_pitch = 0.25
		elif density_changed or grazing_curve_pitch < 0.0 or absf(down - grazing_curve_pitch) >= 0.10:
			grazing_curve_pitch = down
	_refresh_segments()
	var target := to_local(camera.global_position) if camera else Vector3.ZERO
	var previous_lod := root_lod
	if adaptive:
		if not grid_library:
			_prepare_grids()
		if density_changed or root_lod == -1:
			for level in tree_depth + 1:
				_shadow_grid(level).get_rid()
		root_lod = tree_depth
	else:
		_update_root_lod(target)
	var shadows_changed := morph_changed or shadow_setting != SHADOW_quality or previous_lod != root_lod
	var view := -camera.global_basis.z if camera else Vector3.ZERO
	var turned := not regular and prototype_error_px > 0.0 and prototype_view.dot(view) < 0.9976
	if (not shadows_changed and not turned and not density_changed and not adaptive_changed
			and (tree_depth == 0 or focus.distance_squared_to(target) < 1.0)):
		return
	focus = target
	prototype_camera = camera
	prototype_view = view
	shadow_setting = SHADOW_quality
	partition.clear()
	prototype_next_splits.clear()
	_visit(Rect2(Vector2.ZERO, Vector2.ONE), 0)
	prototype_splits.assign(prototype_next_splits)
	if not shadows_changed and prototype_shadow_range <= 0.0 and leaves == partition.keys():
		if adaptive_changed:
			_update_adaptive_grids(camera)
		return
	for rect in leaves:
		if partition.has(rect):
			continue
		var node := active[rect]
		node.hide()
		pools[int(round(log(1.0 / rect.size.x) / log(2.0)))].append(node)
		active.erase(rect)
		seams.erase(rect)
	leaves.assign(partition.keys())
	visible_count = leaves.size()
	for rect in leaves:
		var level := partition[rect]
		var added := not active.has(rect)
		if added:
			active[rect] = _acquire_patch(rect, level)
		var patch := active[rect]
		if added or shadows_changed:
			var lod := tree_depth - level
			if level == 0:
				lod = root_lod
				patch.set_instance_shader_parameter("patch_segments", Vector2(_target_segments(lod)))
			patch.set_instance_shader_parameter("lod_level", lod)
			# Negative levels select the lightweight regular path without another instance uniform.
			var levels_to_blend := -float(tree_depth) if morph else (float(tree_depth) if geomorph and not adaptive else 0.0)
			patch.set_instance_shader_parameter("morph_levels", levels_to_blend)
			patch.set_instance_shader_parameter("root_distance", regular_ranges[lod] if morph else _root_distance())
		var step := rect.size.x * 0.501
		var center := rect.get_center()
		var strides := Vector4(
			_edge_stride(center + Vector2.LEFT * step, rect.size.x),
			_edge_stride(center + Vector2.RIGHT * step, rect.size.x),
			_edge_stride(center + Vector2.UP * step, rect.size.x),
			_edge_stride(center + Vector2.DOWN * step, rect.size.x))
		var seams_changed := added or seams[rect] != strides
		if seams_changed:
			patch.set_instance_shader_parameter("edge_strides", strides)
			seams[rect] = strides
		if shadows_changed or seams_changed or prototype_shadow_range > 0.0:
			_sync_patch_shadows(patch, rect, level, strides, shadows_changed or seams_changed)
		if added:
			patch.show()
	if adaptive:
		_update_adaptive_grids(camera)

## Adapt the visible grid to internal render pixels. Shadows keep their own grid.
## The frustum-clipped reference plane estimates coverage before scene occlusion.
func _update_adaptive_grids(camera: Camera3D) -> void:
	var counts: Dictionary[Rect2, Vector2i] = {}
	var selected: Dictionary[Rect2, PlaneMesh] = {}
	for rect in leaves:
		var level := partition[rect]
		var mesh := active[rect].mesh as PlaneMesh
		var old := Vector2i.ZERO
		if mesh != planes[level]:
			old = Vector2i(mesh.subdivide_width + 1, mesh.subdivide_depth + 1)
		var ideal := _regular_grid(level)
		if experimental_irregular_lod:
			ideal = _adaptive_grid_counts(camera, rect, level, old)
			var minimum := 1 << (tree_depth - level)
			ideal.x = _limit_axis(ideal.x, pixels.size.x >> level, minimum)
			ideal.y = _limit_axis(ideal.y, pixels.size.y >> level, minimum)
		selected[rect] = grid_library.meshes[ideal]
		counts[rect] = ideal
	var edge_counts: Dictionary[Rect2, Vector4] = {}
	var edge_offsets := [Vector2.LEFT, Vector2.RIGHT, Vector2.UP, Vector2.DOWN]
	# Traversal order can place a fine leaf before its coarse neighbour.
	# Compute the common lattice on the coarser leaf first.
	for level in tree_depth + 1:
		for rect in leaves:
			if partition[rect] != level:
				continue
			var grid := counts[rect]
			var edges := Vector4(grid.y, grid.y, grid.x, grid.x)
			for edge in 4:
				var across: Vector2 = edge_offsets[edge]
				var along := Vector2.DOWN if edge < 2 else Vector2.RIGHT
				var boundary := rect.get_center() + across * (rect.size.x * 0.5 + 0.0001)
				var neighbour := _adaptive_leaf_at(boundary)
				if not neighbour.has_area():
					continue
				if neighbour.size.x > rect.size.x:
					edges[edge] = edge_counts[neighbour][edge ^ 1] * rect.size.x / neighbour.size.x
					continue
				var steps := 1 << (tree_depth - level)
				var minimum := 1.0
				var desired := edges[edge]
				for i in steps:
					var offset := ((i + 0.5) / steps - 0.5) * rect.size.x
					var adjacent := _adaptive_leaf_at(boundary + along * offset)
					if not adjacent.has_area():
						continue
					var ratio := rect.size.x / adjacent.size.x
					minimum = maxf(minimum, ratio)
					desired = minf(desired, counts[adjacent][1 if edge < 2 else 0] * ratio)
				edges[edge] = maxf(minimum, pow(2.0, floor(log(desired) / log(2.0))))
			edge_counts[rect] = edges
	for rect in leaves:
		var patch := active[rect]
		var grid := counts[rect]
		var encoded := -edge_counts[rect]
		if patch.mesh != selected[rect]:
			patch.mesh = selected[rect]
		if patch.get_instance_shader_parameter("patch_segments") != Vector2(grid):
			patch.set_instance_shader_parameter("patch_segments", Vector2(grid))
		if patch.get_instance_shader_parameter("edge_strides") != encoded:
			patch.set_instance_shader_parameter("edge_strides", encoded)

## Find the covering leaf at a normalized point, checking the aligned ancestors.
func _adaptive_leaf_at(point: Vector2) -> Rect2:
	if not Rect2(Vector2.ZERO, Vector2.ONE).has_point(point):
		return Rect2()
	for level in tree_depth + 1:
		var width := 1.0 / (1 << level)
		var rect := Rect2((point / width).floor() * width, Vector2.ONE * width)
		if partition.has(rect):
			return rect
	return Rect2()

## Keep experimental axes resident even when the atlas cap falls between buckets.
func _limit_axis(count: int, available: int, minimum: int) -> int:
	if count <= available:
		return count
	return GRID_AXES[GRID_AXES.bsearch(maxi(available, minimum), false) - 1]

## Use a nested lattice, capped by the actual allocated heightmap at the
## finest leaf. Coarser leaves retain the same interval count over more land.
func _regular_grid(level: int) -> Vector2i:
	var limit := mini(regular_intervals, mini(pixels.size.x, pixels.size.y) >> tree_depth)
	var intervals := 1 << (tree_depth - level)
	while intervals * 2 <= mini(limit, 512):
		intervals *= 2
	return Vector2i.ONE * intervals

## Inverse-distance falloff normalized to hit both endpoints. Use the closest
## point on the reference plane so large leaves retain detail near the player.
func _patch_density(lo: Vector2, hi: Vector2, height: float) -> float:
	var start := adaptive_density_falloff_start
	var end := adaptive_density_falloff_end
	if end <= start:
		return adaptive_vertices_per_pixel
	var eye := adaptive_camera_transform.origin
	var local_eye := to_local(eye)
	var nearest := Vector3(clampf(local_eye.x, lo.x, hi.x), height, clampf(local_eye.z, lo.y, hi.y))
	var distance := eye.distance_to(to_global(nearest))
	var t := clampf((distance - start) / (end - start), 0.0, 1.0)
	var weight := t * end / lerpf(maxf(start, 1.0), end, t)
	return lerpf(adaptive_vertices_per_pixel, minf(adaptive_minimum_density, adaptive_vertices_per_pixel), weight)

## Fit the grid's product to projected area and its aspect ratio to the
## projected X/Z axes. Use the clipped polygon so the near plane stays finite.
func _adaptive_grid_counts(camera: Camera3D, rect: Rect2, level: int, old: Vector2i) -> Vector2i:
	var size := rect.size * metres
	var lo := (rect.position - Vector2.ONE * 0.5) * metres
	var hi := lo + size
	var height := SNOW_MAX_HEIGHT * 0.5
	var poly := PackedVector3Array([
		to_global(Vector3(lo.x, height, lo.y)), to_global(Vector3(hi.x, height, lo.y)),
		to_global(Vector3(hi.x, height, hi.y)), to_global(Vector3(lo.x, height, hi.y))
	])
	var minimum := 1 << (tree_depth - level)
	for plane in adaptive_frustum:
		var side := 1.0 if plane.distance_to(adaptive_frustum_inside) >= 0.0 else -1.0
		var clipped := PackedVector3Array()
		for i in poly.size():
			var a := poly[i]
			var b := poly[(i + 1) % poly.size()]
			var da := plane.distance_to(a) * side
			var db := plane.distance_to(b) * side
			if da >= 0.0:
				clipped.append(a)
			if (da >= 0.0) != (db >= 0.0):
				clipped.append(a.lerp(b, da / (da - db)))
		poly = clipped
		if poly.size() < 3:
			return Vector2i.ONE * minimum
	var ground_area := 0.0
	var screen_area := 0.0
	var center := Vector3.ZERO
	var ground_origin := to_local(poly[0])
	var screen_origin := camera.unproject_position(poly[0]) * adaptive_scale
	for i in poly.size():
		var a := to_local(poly[i]) - ground_origin
		var b := to_local(poly[(i + 1) % poly.size()]) - ground_origin
		ground_area += Vector2(a.x, a.z).cross(Vector2(b.x, b.z))
		var pa := camera.unproject_position(poly[i]) * adaptive_scale - screen_origin
		var pb := camera.unproject_position(poly[(i + 1) % poly.size()]) * adaptive_scale - screen_origin
		screen_area += pa.cross(pb)
		center += poly[i]
	center /= poly.size()
	var area_fraction := clampf(absf(ground_area) * 0.5 / (size.x * size.y), 0.001, 1.0)
	var pixels := minf(absf(screen_area) * 0.5 / area_fraction, adaptive_viewport_size.x * adaptive_viewport_size.y * 2.0)
	var px := camera.unproject_position(center)
	var step := 0.005
	var dx := camera.unproject_position(center + global_basis.x * size.x * step).distance_to(px)
	var dz := camera.unproject_position(center + global_basis.z * size.y * step).distance_to(px)
	var aspect := clampf(dx / maxf(dz, 0.001), 0.0625, 16.0)
	var vertex_count := pixels * _patch_density(lo, hi, height)
	var ideal := Vector2(sqrt(vertex_count * aspect), sqrt(vertex_count / aspect)) - Vector2.ONE
	var x := _adaptive_grid_axis(ideal.x, minimum, old.x)
	# Compensate for rounding one axis when choosing the other.
	var adjusted_z := (clampf(ideal.x, minimum, 512) + 1.0) * (ideal.y + 1.0) / (x + 1.0) - 1.0
	return Vector2i(x, _adaptive_grid_axis(adjusted_z, minimum, old.y))

## Choose only resident dimensions. Every dyadic seam minimum is in GRID_AXES.
func _adaptive_grid_axis(ideal: float, minimum: int, old: int) -> int:
	ideal = clampf(ideal, minimum, 512)
	if old >= minimum and absf(ideal - old) <= maxf(0.75, old * 0.15):
		return old
	var upper := GRID_AXES.bsearch(ceili(ideal))
	if upper == 0:
		return GRID_AXES[0]
	var low := GRID_AXES[upper - 1]
	var high := GRID_AXES[upper]
	return low if ideal * ideal < low * high else high

## Rebind caster geometry only for new or changed leaves. Range changes only
## toggle visibility on already configured casters.
func _sync_patch_shadows(patch: MeshInstance3D, rect: Rect2, level: int, strides: Vector4, bindings_dirty: bool) -> void:
	var lod := root_lod if level == 0 else tree_depth - level
	var cast := lod < SHADOW_quality
	if prototype_shadow_range > 0.0:
		var patch_center := (rect.get_center() - Vector2.ONE * 0.5) * metres
		var gap := ((Vector2(focus.x, focus.z) - patch_center).abs() - rect.size * metres * 0.5).max(Vector2.ZERO)
		cast = cast and gap.length_squared() < prototype_shadow_range * prototype_shadow_range
	var caster := patch.get_node_or_null("PrototypeCaster") as MeshInstance3D if not prototype_shadow_planes.is_empty() else null
	var use_proxy := cast and prototype_coarse_shadows
	if use_proxy and (bindings_dirty or not caster or not caster.visible):
		_update_prototype_caster(patch, caster, level, strides)
	elif not use_proxy and caster and caster.visible:
		caster.hide()
	var casting := GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast and not use_proxy else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if patch.cast_shadow != casting:
		patch.cast_shadow = casting

## Use an independently displaced, lower-density grid in the shadow passes.
func _update_prototype_caster(patch: MeshInstance3D, caster: MeshInstance3D, level: int, strides: Vector4) -> void:
	if not caster:
		caster = MeshInstance3D.new()
		caster.name = "PrototypeCaster"
		caster.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		caster.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
		patch.add_child(caster)
	if prototype_simple_caster and not prototype_caster_material:
		prototype_caster_material = ShaderMaterial.new()
		prototype_caster_material.shader = preload("../shaders/snow_caster_prototype.gdshader")
		prototype_caster_material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
		var height = material.get_shader_parameter("max_height")
		if height != null:
			prototype_caster_material.set_shader_parameter("max_height", height)
	caster.material_override = prototype_caster_material if prototype_simple_caster else material
	var coarse := _shadow_grid(level)
	var counts := Vector2(coarse.subdivide_width + 1, coarse.subdivide_depth + 1)
	caster.mesh = coarse
	caster.custom_aabb = patch.custom_aabb
	for parameter in [&"surface_bounds", &"snap_border", &"leaf_size", &"patch_extent", &"patch_center", &"UV_local_coordinates"]:
		caster.set_instance_shader_parameter(parameter, patch.get_instance_shader_parameter(parameter))
	caster.set_instance_shader_parameter("patch_segments", counts)
	caster.set_instance_shader_parameter("edge_strides", strides)
	caster.show()

## Prewarm every caster depth in adaptive mode. Resize only on settings changes.
func _shadow_grid(level: int) -> PlaneMesh:
	if not prototype_shadow_planes.has(level):
		var plane := PlaneMesh.new()
		plane.size = planes[level].size
		prototype_shadow_planes[level] = plane
	var coarse: PlaneMesh = prototype_shadow_planes[level]
	var original: PlaneMesh = planes[level]
	var alignment := 1 << tree_depth if prototype_error_px > 0.0 and level > 0 else 2
	var counts := Vector2(original.subdivide_width + 1, original.subdivide_depth + 1)
	counts = (counts / (2 * alignment)).round().max(Vector2.ONE) * alignment
	if coarse.subdivide_width != int(counts.x) - 1:
		coarse.subdivide_width = int(counts.x) - 1
	if coarse.subdivide_depth != int(counts.y) - 1:
		coarse.subdivide_depth = int(counts.y) - 1
	return coarse

## Check only aligned ancestors of the adjacent cell. Equal or finer edges need no stitch.
func _edge_stride(point: Vector2, width: float) -> float:
	var size := width * 2.0
	while size <= 1.0:
		if partition.has(Rect2((point / size).floor() * size, Vector2.ONE * size)):
			return size / width
		size *= 2.0
	return 1.0

## Collect the target leaves without changing any render nodes.
func _visit(rect: Rect2, level: int) -> void:
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	var size := rect.size * metres
	var gap := ((Vector2(focus.x, focus.z) - center).abs() - size * 0.5).max(Vector2.ZERO)
	var distance_sq := gap.length_squared() + focus.y * focus.y
	var split := level < tree_depth and distance_sq < LOD_1_DIST * (1 << (2 * (tree_depth - level - 1)))
	var regular := adaptive_target > 0.0 and not experimental_irregular_lod
	if regular and level < tree_depth:
		# Match the shader reference plane in XYZ. Reserve extra travel for
		# the six-tick tree cadence independently of snow compression.
		var vertical := focus.y - SNOW_MAX_HEIGHT * 0.5
		distance_sq = gap.length_squared() + vertical * vertical
		var reach := regular_ranges[tree_depth - level - 1] * (7.0 / 6.0)
		if prototype_splits.has(rect):
			reach *= 1.12
		split = distance_sq < reach * reach
	elif split and prototype_error_px > 0.0 and is_instance_valid(prototype_camera):
		split = distance_sq < LOD_1_DIST or _prototype_needs_split(rect, center, size)
	if not regular and not split and level < tree_depth and adaptive_target > 0.0:
		# Free a large projected patch from the per-mesh subdivision ceiling.
		var counts := _adaptive_grid_counts(prototype_camera, rect, level, Vector2i.ZERO)
		var threshold := 172 if prototype_splits.has(rect) else 208
		split = maxi(counts.x, counts.y) > threshold
	if split:
		if regular or prototype_error_px > 0.0:
			prototype_next_splits[rect] = true
		for offset in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN, Vector2.ONE]:
			_visit(Rect2(rect.position + offset * rect.size * 0.5, rect.size * 0.5), level + 1)
		return
	partition[rect] = level

## Estimate the projected vertical error at the closest point of this patch.
## This first experiment uses a spacing-based estimate rather than a live atlas error bound.
func _prototype_needs_split(rect: Rect2, center: Vector2, size: Vector2) -> bool:
	var closest := Vector2(focus.x, focus.z).clamp(center - size * 0.5, center + size * 0.5)
	var base := to_global(Vector3(closest.x, SNOW_MAX_HEIGHT * 0.5, closest.y))
	# Keep distance refinement around the near plane and just behind the camera.
	if prototype_camera.is_position_behind(base):
		return true
	var spacing_m := (size / Vector2(lod_reference_segments)).length()
	var displaced := base + Vector3.UP * minf(spacing_m * 0.24, 0.15)
	var error_px := prototype_camera.unproject_position(base).distance_to(prototype_camera.unproject_position(displaced))
	error_px *= get_viewport().scaling_3d_scale
	var threshold := prototype_error_px * (0.85 if prototype_splits.has(rect) else 1.15)
	return error_px > threshold

## Bind depth-specific resources once, normally while loading the field.
func _make_patch(level: int) -> MeshInstance3D:
	var patch := MeshInstance3D.new()
	patch.hide()
	patch.mesh = planes[level]
	patch.material_override = material
	patch.gi_mode = snow_mesh.gi_mode
	if lightmap_instance.is_valid():
		patch.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	patch.set_instance_shader_parameter("surface_bounds", Vector4(region.position.x, region.position.y, region.end.x, region.end.y))
	patch.set_instance_shader_parameter("snap_border", snap_border)
	patch.set_instance_shader_parameter("patch_segments", Vector2(segments))
	patch.set_instance_shader_parameter("detail_repeats", metres / TILE_SIZE / region.size)
	patch.set_instance_shader_parameter("baked_ambient_fill", baked_ambient_fill if lightmap_instance.is_valid() else 0.0)
	patch.set_instance_shader_parameter("leaf_size", metres / (1 << level))
	patch.set_instance_shader_parameter("patch_extent", region.size / (1 << level))
	add_child(patch)
	patches.append(patch)
	return patch

## Position the vertices and their culling bounds together, leaving each mesh at the
## body origin. Reused leaves must never interpolate between unrelated positions.
func _acquire_patch(rect: Rect2, level: int) -> MeshInstance3D:
	var patch: MeshInstance3D = _make_patch(level) if pools[level].is_empty() else pools[level].pop_back()
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	patch.set_instance_shader_parameter("patch_center", center)
	patch.mesh = planes[level]
	patch.set_instance_shader_parameter("patch_segments", Vector2(segments))
	var size := rect.size * metres
	var corner := center - size * 0.5
	patch.custom_aabb = AABB(Vector3(corner.x, 0, corner.y), Vector3(size.x, SNOW_MAX_HEIGHT, size.y))
	patch.set_instance_shader_parameter("UV_local_coordinates", local_to_atlas_uv(rect.position))
	if lightmap_instance.is_valid():
		# A reused leaf must sample its new footprint in the same field-wide bake.
		var patch_lightmap := Rect2(
			lightmap_rect.position + rect.position * lightmap_rect.size,
			rect.size * lightmap_rect.size
		)
		RenderingServer.instance_geometry_set_lightmap(
			patch.get_instance(), lightmap_instance, patch_lightmap, lightmap_slice
		)
	return patch

## Deprecated viewport-era visual stamp. The atlas manager schedules the draw.
func snow_compression_event(local_uv: Vector2, radius: float, depth: float = 1.0) -> Error:
	return GPU_snow_compression_event(local_uv, radius, depth)

## Deprecated synchronous CPU-only stamp.
func CPU_snow_compression_event(local_uv: Vector2, radius: float, depth: float) -> Error:
	CPU_snow_compression_event_radial(local_uv, radius, depth)
	return OK

## Deprecated downsampling hook. Shapes already use native sample spacing.
func CPU_create_low_res_heightmap() -> void:
	CPU_collision_update()

## Deprecated publication hook.
func update_collision() -> void:
	CPU_collision_update()

## Deprecated queue drain for callers that require immediate physics.
func flush_queued_compression_events() -> void:
	CPU_collision_update()

## Cache valid texel centres in atlas UVs on this field's private material.
## Empty mip interiors keep the shader's small-reservation fallback.
func _cache_snow_bounds() -> void:
	for mip in [0, 3, 6]:
		var side := float(SnowComputeManager.atlas_resolution) / float(1 << mip)
		var lo := ((region.position * side).ceil() + Vector2.ONE * 0.5) / side
		var hi := ((region.end * side).floor() - Vector2.ONE * 0.5) / side
		var bounds := Vector4(lo.x, lo.y, hi.x, hi.y) if lo.x <= hi.x and lo.y <= hi.y else Vector4.ZERO
		material.set_shader_parameter("atlas_bounds_%d" % mip, bounds)
