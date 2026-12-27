@tool
@abstract
extends "unified_snow_stamps.gd"
## Unified snow, layer 5 of 6. The pool of mesh patches that draw the field, their seams and their shadows.
##
## The field is a quadtree. Each visible [i]leaf[/i] is a normalized rectangle drawn by one [i]patch[/i], a mesh
## instance taken from a pool. A leaf one level deeper covers half the width with the same number of vertices.

## Distance squared, in metres, inside which a leaf always splits to the finest level. That is 8 m.
const NEAR_SPLIT_SQ := 64.0
## Vertex intervals along 6 m at 1080p, for each mesh quality.
const INTERVALS_PER_TILE := [32, 64, 128]
## Coarsest level of detail.
const LAST_LOD := 5
## Deepest quadtree level allowed by each mesh quality.
const QUALITY_DEPTH := [3, 4, 5]

## Upper bound on quadtree splits. Mesh quality caps depth at 3, 4 or 5. Zero gives a single rectangular snippet.
@export_range(0, 7) var levels := 4
## Reserve render nodes per depth during loading. Zero grows the pool on demand.
@export_range(0, 64) var prewarm_per_level := 36

## Quadtree levels in use.
var tree_depth := 0
## Intervals per leaf, shared by every depth so parent grids align exactly.
var segments := Vector2i.ZERO
## Intervals used to judge screen error, unaffected by the view angle.
var lod_reference_segments := Vector2i.ZERO
## Level of the field while a single patch covers it, or -1 to recompute.
var root_lod := -1
## Last camera location used to rebuild the tree, in body coordinates.
var focus := Vector3.INF
## Normalized leaf rectangles in traversal order, used to find coarser neighbours.
var leaves: Array[Rect2] = []
## Number of visible leaves in this traversal.
var visible_count := 0
## The next partition maps each normalized rectangle to its subdivision depth.
var partition: Dictionary[Rect2, int] = {}
## Visible rectangles retain their nodes across splits elsewhere in the tree.
var active: Dictionary[Rect2, MeshInstance3D] = {}
## Last uploaded coarse-edge steps for surviving patches.
var seams: Dictionary[Rect2, Vector4] = {}
## Pooled render nodes in allocation order.
var patches: Array[MeshInstance3D] = []
## One reusable plane per subdivision depth.
var planes: Array[PlaneMesh] = []
## Retired nodes remain bound to the plane of their depth for later reuse.
var pools: Array[Array] = []

## Projected error in internal pixels that makes a leaf split. Zero splits by distance only.
var max_screen_error_px := 0.0
## Vertices per pixel requested from the resident grids. Zero while the fixed planes are used, -1 before the first update.
var adaptive_target := -1.0
## Keep the smooth vertex profile within its measured screen-density budget at shallow pitch.
var grazing_density_curve := false
## View steepness the curve last used, from 0 (horizontal) to 1 (straight down). Negative before the first update.
var grazing_curve_pitch := -1.0

## Farthest distance in metres at which patches cast shadows. Zero has no limit.
var shadow_range := 0.0
## Draw shadows from a separate, coarser grid.
var coarse_shadows := false
## Draw those shadows with a minimal material.
var simple_shadow_material := false
var shadow_material: ShaderMaterial
## Coarser shadow plane of each level.
var shadow_planes: Dictionary[int, PlaneMesh] = {}
## Detect changes from the game's graphics settings even with a stationary camera.
var shadow_setting := -1

#region Patch pool

## Create the planes and warm the pool, one level at a time.
func _build_patches() -> void:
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

## Bind depth-specific resources once, normally while loading the field.
func _make_patch(level: int) -> MeshInstance3D:
	var patch := MeshInstance3D.new()
	patch.transform = ground_shear()
	patch.hide()
	patch.mesh = planes[level]
	patch.material_override = material
	patch.gi_mode = snow_mesh.gi_mode
	if lightmap_instance.is_valid():
		patch.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	patch.set_instance_shader_parameter("surface_bounds", Vector4(region.position.x, region.position.y, region.end.x, region.end.y))
	patch.set_instance_shader_parameter("snap_border", snap_border)
	patch.set_instance_shader_parameter("corner_radius", Outline.usable_radius(metres, corner_radius))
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

## Hide the patches of leaves that left the partition and return them to their pool.
func _retire_missing_leaves() -> void:
	for rect in leaves:
		if partition.has(rect):
			continue
		var node := active[rect]
		node.hide()
		pools[int(round(log(1.0 / rect.size.x) / log(2.0)))].append(node)
		active.erase(rect)
		seams.erase(rect)

## Point the materials at the shared atlas texture, without replacing customized materials.
func _bind_atlas_texture() -> void:
	if material:
		material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
	if shadow_material:
		shadow_material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)

#endregion

#region Vertex density

## Match the original 6 m grids at 1080p. Round each axis to an even
## interval count so adjacent fine leaves meet at a parent vertex.
static func leaf_segments(size_m: Vector2, height_px: float, quality: int) -> Vector2i:
	var density: float = INTERVALS_PER_TILE[clampi(quality, 0, 2)] * height_px / (1080.0 * TILE_SIZE)
	return Vector2i((size_m * (density * 0.5)).round().max(Vector2.ONE)) * 2

## Compute binary splits from longest side bounded by levels and LAST_LOD.
func _leaf_depth() -> int:
	var longest_side := maxf(metres.x, metres.y)
	return clampi(ceili(log(longest_side / TILE_SIZE) / log(2.0)), 0, mini(levels, LAST_LOD))

## Use scaled viewport height and dimensions at the requested depth.
func _target_segments(lod: int = tree_depth, apply_grazing_curve := true) -> Vector2i:
	var vp := get_viewport()
	var height := vp.get_texture().get_height() * vp.scaling_3d_scale
	if apply_grazing_curve and grazing_density_curve and grazing_curve_pitch >= 0.0:
		# Keep the overhead density. Foreshortened snow can use wider grid spacing.
		height *= lerpf(0.53, 1.0, smoothstep(0.04, 0.74, grazing_curve_pitch))
	var counts := leaf_segments(metres / (1 << lod), height, mesh_quality)
	var max_depth := mini(planes.size() - 1, QUALITY_DEPTH[clampi(mesh_quality, 0, 2)]) if not planes.is_empty() else tree_depth
	if max_screen_error_px > 0.0 and lod <= max_depth:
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
	while lod < LAST_LOD and distance_sq >= NEAR_SPLIT_SQ * (1 << (2 * lod)):
		lod += 1
	if lod == root_lod:
		return
	root_lod = lod
	var counts := _target_segments(lod)
	planes[0].subdivide_width = counts.x - 1
	planes[0].subdivide_depth = counts.y - 1

## The nearest split is always 8 m, regardless of the body's extent.
func _root_distance() -> float:
	return sqrt(NEAR_SPLIT_SQ) * 0.5 * (1 << tree_depth)

## Describe the finest mesh this field would use, for the editor message.
func _describe_mesh(texture_size: Vector2i) -> String:
	var depth := mini(_leaf_depth(), QUALITY_DEPTH[clampi(mesh_quality, 0, 2)])
	return _density_summary(_target_segments(depth), depth, texture_size)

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

#endregion

#region Seams

## Ratio between the neighbour's width and this leaf's on the left, right, upper and lower edges.
func _edge_strides_of(rect: Rect2) -> Vector4:
	var step := rect.size.x * 0.501
	var center := rect.get_center()
	return Vector4(
		_edge_stride(center + Vector2.LEFT * step, rect.size.x),
		_edge_stride(center + Vector2.RIGHT * step, rect.size.x),
		_edge_stride(center + Vector2.UP * step, rect.size.x),
		_edge_stride(center + Vector2.DOWN * step, rect.size.x))

## Check only aligned ancestors of the adjacent cell. Equal or finer edges need no stitch.
func _edge_stride(point: Vector2, width: float) -> float:
	var size := width * 2.0
	while size <= 1.0:
		if partition.has(Rect2((point / size).floor() * size, Vector2.ONE * size)):
			return size / width
		size *= 2.0
	return 1.0

#endregion

#region Shadows

## Rebind caster geometry only for new or changed leaves. Range changes only
## toggle visibility on already configured casters.
func _sync_patch_shadows(patch: MeshInstance3D, rect: Rect2, level: int, strides: Vector4, bindings_dirty: bool) -> void:
	var lod := root_lod if level == 0 else tree_depth - level
	var cast := lod < shadow_quality
	if shadow_range > 0.0:
		var patch_center := (rect.get_center() - Vector2.ONE * 0.5) * metres
		var gap := ((Vector2(focus.x, focus.z) - patch_center).abs() - rect.size * metres * 0.5).max(Vector2.ZERO)
		cast = cast and gap.length_squared() < shadow_range * shadow_range
	var caster := patch.get_node_or_null("ShadowCaster") as MeshInstance3D if not shadow_planes.is_empty() else null
	var use_proxy := cast and coarse_shadows
	if use_proxy and (bindings_dirty or not caster or not caster.visible):
		_update_shadow_caster(patch, caster, level, strides)
	elif not use_proxy and caster and caster.visible:
		caster.hide()
	var casting := GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast and not use_proxy else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if patch.cast_shadow != casting:
		patch.cast_shadow = casting

## Use an independently displaced, lower-density grid in the shadow passes.
func _update_shadow_caster(patch: MeshInstance3D, caster: MeshInstance3D, level: int, strides: Vector4) -> void:
	if not caster:
		caster = MeshInstance3D.new()
		caster.name = "ShadowCaster"
		caster.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		caster.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
		patch.add_child(caster)
	if simple_shadow_material and not shadow_material:
		shadow_material = ShaderMaterial.new()
		shadow_material.shader = preload("../shaders/snow_caster_prototype.gdshader")
		shadow_material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
		var height = material.get_shader_parameter("max_height")
		if height != null:
			shadow_material.set_shader_parameter("max_height", height)
	caster.material_override = shadow_material if simple_shadow_material else material
	var coarse := _shadow_grid(level)
	var counts := Vector2(coarse.subdivide_width + 1, coarse.subdivide_depth + 1)
	caster.mesh = coarse
	caster.custom_aabb = patch.custom_aabb
	for parameter in [&"surface_bounds", &"snap_border", &"corner_radius", &"leaf_size", &"patch_extent", &"patch_center", &"UV_local_coordinates"]:
		caster.set_instance_shader_parameter(parameter, patch.get_instance_shader_parameter(parameter))
	caster.set_instance_shader_parameter("patch_segments", counts)
	caster.set_instance_shader_parameter("edge_strides", strides)
	caster.show()

## Prewarm every caster depth in adaptive mode. Resize only on settings changes.
func _shadow_grid(level: int) -> PlaneMesh:
	if not shadow_planes.has(level):
		var plane := PlaneMesh.new()
		plane.size = planes[level].size
		shadow_planes[level] = plane
	var coarse: PlaneMesh = shadow_planes[level]
	var original: PlaneMesh = planes[level]
	var alignment := 1 << tree_depth if max_screen_error_px > 0.0 and level > 0 else 2
	var counts := Vector2(original.subdivide_width + 1, original.subdivide_depth + 1)
	counts = (counts / (2 * alignment)).round().max(Vector2.ONE) * alignment
	if coarse.subdivide_width != int(counts.x) - 1:
		coarse.subdivide_width = int(counts.x) - 1
	if coarse.subdivide_depth != int(counts.y) - 1:
		coarse.subdivide_depth = int(counts.y) - 1
	return coarse

#endregion
