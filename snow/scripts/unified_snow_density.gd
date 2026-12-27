@tool
@abstract
extends "unified_snow_patches.gd"
## Unified snow, layer 6 of 6. Mesh grids chosen per leaf instead of one fixed plane per level.
##
## [i]Regular[/i] grids, the default, halve their spacing at each split so neighbours always line up. [i]Irregular[/i]
## grids follow the projected size on screen and are experimental. Every grid that the settings of the field can ask for
## is built while loading, so moving the camera only swaps meshes.

## Adaptive meshes use normalized dimensions. The shader expands them to each patch.
const GRID_AXES: Array[int] = [1, 2, 3, 4, 5, 6, 8, 10, 13, 16, 20, 25, 32, 40, 51, 64, 81, 102, 128, 161, 203, 256, 323, 406, 512]
## Transition ends here in metres at the finest level. LOD Aggressiveness scales coarser rings.
const REGULAR_MORPH_END := 6.0
## Metres added to the reach of the near ring, because the leaves only follow the camera after it moved a metre.
const NEAR_RING_MARGIN := 1.0
## Share of the first blend range at which the near ring ends. The next blend starts there, so its square must match
## [code]NEAR_RING_END[/code] in snow.gdshader.
const NEAR_RING_SHARE := 0.7
## Factor on the reach of a leaf that is already split or in the near ring. Raising it holds leaves longer, which avoids
## flicker at the borders but keeps more vertices.
const HOLD_REACH := 1.12

## Positive enables resident grids. Only experimental irregular LOD uses this
## as a strict screen target. Zero keeps the fixed planes and grazing curve.
## Change in the Remote Inspector while the game is running to compare densities.
@export_range(0.0, 1.0, 0.000001) var adaptive_vertices_per_pixel := 0.0
## Discouraged on disturbed snow. Independent X/Z changes can move crater rims.
@export var experimental_irregular_lod := false
## Collapse regular dyadic grids onto their parent before sampling the atlas.
@export var regular_geomorph := true
## Regular intervals per patch before the atlas cap. Each split halves spacing.
@export_enum("16:16", "32:32", "64:64", "128:128", "256:256") var regular_intervals: int = 64
## Regular linear grid density falls as distance raised to this power. One doubles
## the range per level. Larger values coarsen sooner beyond the first ring.
@export_range(0.75, 2.0, 0.05) var lod_aggressiveness := 1.25
## Irregular mode only. Keep the full target out to this camera distance in metres.
@export_range(0.0, 256.0, 0.1, "or_greater") var adaptive_density_falloff_start := 4.0
## Reach the minimum here in metres. End <= start disables distance scaling.
@export_range(0.0, 512.0, 0.1, "or_greater") var adaptive_density_falloff_end := 0.0
## Far vertices per internal pixel, capped at the near target before grid rounding.
@export_range(0.0, 1.0, 0.000001) var adaptive_minimum_density := 0.015625

## Rebuild a smooth surface between the texels of the atlas and shade every pixel from it. Off shows the plain
## bilinear heights, and optimized fields then shade their vertices only. Follows [member SnowSurface.surface_detail].
var smooth_surface := true
## Give the leaves around the camera twice the intervals of the other finest leaves, so that lips and footprints get
## rounder outlines. The ring covers the leaves within [method _near_ring_end] and blends out there with
## [member regular_geomorph]. It changes silhouettes only, since the smooth surface is shaded per pixel.
var fine_near_grid := true
## Intervals per leaf in use. Half of [member regular_intervals] with [member SnowSurface.reduced_detail].
var leaf_intervals := 64
## Read one sample instead of four for the averages behind crystals and glow.
var reduced_averages := false
## Leaves split by the last partition, and finest leaves in the near ring. They stay a little longer, so borders do not
## flicker.
var split_rects: Dictionary[Rect2, bool] = {}
## Growth of the range from one level to the next, derived from [member lod_aggressiveness].
var regular_step := 0.0
## Distance in metres at which each level finishes blending into its parent, finest first.
var regular_ranges := PackedFloat32Array()
## Share normalized grids across fields with matching lightmap layouts.
## Weak references release the library when the last field is freed.
static var grid_libraries: Dictionary[bool, WeakRef] = {}
## Grids used by this field.
var grid_library: GridLibrary
## Last falloff start, falloff end and minimum density applied.
var adaptive_distance_settings := Vector3.ZERO
## Camera state the irregular grids were last computed for.
var adaptive_camera_transform := Transform3D()
## Projection of the camera for the last irregular grids.
var adaptive_projection := Projection()
## 3D resolution scale for the last irregular grids. -1 before the first ones.
var adaptive_scale := -1.0
## Viewport size in pixels for the last irregular grids.
var adaptive_viewport_size := Vector2.ZERO
## Planes of the camera frustum, to give leaves outside the view a coarse grid.
var adaptive_frustum: Array[Plane] = []
## Any point inside the frustum, to tell which side of each plane is visible.
var adaptive_frustum_inside := Vector3.ZERO

## Immutable once uploaded. Shader parameters supply each patch's world size.
class GridLibrary extends RefCounted:
	## Finished grids by their number of intervals along X and Z.
	var meshes: Dictionary[Vector2i, PlaneMesh] = {}
	## Whether the grids carry coordinates for a lightmap.
	var lightmapped: bool

	func _init(with_lightmap: bool) -> void:
		lightmapped = with_lightmap

	## The grid with [param intervals] along X and Z. Builds it when it is asked for the first time.
	func get_grid(intervals: Vector2i) -> PlaneMesh:
		if not meshes.has(intervals):
			meshes[intervals] = _build(intervals)
		return meshes[intervals]

	func _build(intervals: Vector2i) -> PlaneMesh:
		var mesh := PlaneMesh.new()
		mesh.size = Vector2.ONE
		mesh.subdivide_width = intervals.x - 1
		mesh.subdivide_depth = intervals.y - 1
		if lightmapped:
			mesh.uv2_padding = 0.0
			mesh.add_uv2 = true
		mesh.get_rid()
		return mesh

## Build the grids that this field can use, during loading or on first debug opt-in. All pairs of the irregular mode take
## about 0.2 s and 300 MB of graphics memory, so only that mode builds them.
func _prepare_grids() -> void:
	var lightmapped := lightmap_instance.is_valid()
	if grid_libraries.has(lightmapped):
		grid_library = grid_libraries[lightmapped].get_ref() as GridLibrary
	if not grid_library:
		grid_library = GridLibrary.new(lightmapped)
		grid_libraries[lightmapped] = weakref(grid_library)
	if experimental_irregular_lod:
		for x in GRID_AXES:
			for z in GRID_AXES:
				grid_library.get_grid(Vector2i(x, z))
		return
	# The sizes of _regular_grid: powers of two, up to the near ring or the whole field in one leaf.
	var intervals := 1
	while intervals <= mini(maxi(regular_intervals * 2, 1 << tree_depth), 512):
		grid_library.get_grid(Vector2i.ONE * intervals)
		intervals *= 2

#region Regular grids

## Take over the surface chosen in the graphics menu. Returns whether anything changed since the last call.
## Reduced detail halves the intervals everywhere and always has the near ring, which then matches the spacing of SMOOTH.
## Sloped fields have half the intervals and never the near ring. At the foot of a slope the snow fills the picture, and
## the full grid would cost twice as much there.
func _read_surface_settings() -> bool:
	var smooth := surface_detail != SurfaceDetail.CLASSIC
	var reduced := smooth and reduced_detail
	var near := smooth and (reduced or surface_detail == SurfaceDetail.FINE)
	var intervals := maxi(regular_intervals / 2, 16) if reduced else regular_intervals
	if is_sloped():
		near = false
		intervals = maxi(regular_intervals / 2, 16)
	if smooth == smooth_surface and near == fine_near_grid and intervals == leaf_intervals and reduced == reduced_averages:
		return false
	smooth_surface = smooth
	fine_near_grid = near
	leaf_intervals = intervals
	reduced_averages = reduced
	return true

## Recompute the blend ranges after a change of aggressiveness or depth. Returns whether they changed.
func _update_regular_ranges() -> bool:
	var ratio := pow(2.0, 1.0 / clampf(lod_aggressiveness, 0.75, 2.0))
	if ratio == regular_step and regular_ranges.size() == tree_depth + 1:
		return false
	regular_step = ratio
	regular_ranges.resize(tree_depth + 1)
	regular_ranges[0] = REGULAR_MORPH_END
	for i in range(1, tree_depth + 1):
		regular_ranges[i] = regular_ranges[i - 1] * ratio
	material.set_shader_parameter("regular_step", ratio)
	return true

## Use a nested lattice, capped by the actual allocated heightmap at the
## finest leaf. Coarser leaves retain the same interval count over more land.
## [param near] gives a finest leaf of the near ring twice the intervals, up to two per texel.
func _regular_grid(level: int, near := false) -> Vector2i:
	var limit := mini(leaf_intervals, mini(pixels.size.x, pixels.size.y) >> tree_depth)
	if near:
		limit *= 2
	var intervals := 1 << (tree_depth - level)
	while intervals * 2 <= mini(limit, 512):
		intervals *= 2
	return Vector2i.ONE * intervals

## Distance in metres at which the near ring has blended into the finest leaves. The next blend starts right there,
## see [code]regular_morph_uv[/code] in the shader.
func _near_ring_end() -> float:
	return regular_ranges[0] * NEAR_RING_SHARE

## Whether a finest leaf belongs to the near ring at this squared distance in metres. [param inside] tells whether it
## did before, which holds it a little longer.
func _in_near_ring(distance_sq: float, inside: bool) -> bool:
	if not fine_near_grid:
		return false
	var reach := (_near_ring_end() + NEAR_RING_MARGIN) * (HOLD_REACH if inside else 1.0)
	return distance_sq < reach * reach

## Tell the shader whether a finest leaf starts blending one ring earlier.
func _set_near_ring(patch: MeshInstance3D, near: bool) -> void:
	var lod := -1 if near else 0
	if patch.get_instance_shader_parameter("lod_level") != lod:
		patch.set_instance_shader_parameter("lod_level", lod)

#endregion

#region Applying grids to leaves

## Adapt the visible grid to internal render pixels. Shadows keep their own grid.
## The frustum-clipped reference plane estimates coverage before scene occlusion.
func _update_adaptive_grids(camera: Camera3D) -> void:
	var counts: Dictionary[Rect2, Vector2i] = {}
	for rect in leaves:
		var level := partition[rect]
		var mesh := active[rect].mesh as PlaneMesh
		var old := Vector2i.ZERO
		if mesh != planes[level]:
			old = Vector2i(mesh.subdivide_width + 1, mesh.subdivide_depth + 1)
		var near := level == tree_depth and split_rects.has(rect)
		var ideal := _regular_grid(level, near)
		if experimental_irregular_lod:
			ideal = _adaptive_grid_counts(camera, rect, level, old)
			var minimum := 1 << (tree_depth - level)
			ideal.x = _limit_axis(ideal.x, pixels.size.x >> level, minimum)
			ideal.y = _limit_axis(ideal.y, pixels.size.y >> level, minimum)
		counts[rect] = ideal
	var edge_counts := _match_grid_edges(counts)
	for rect in leaves:
		var patch := active[rect]
		var grid := counts[rect]
		var encoded := -edge_counts[rect]
		var mesh := grid_library.get_grid(grid)
		if patch.mesh != mesh:
			patch.mesh = mesh
		if regular_geomorph and not experimental_irregular_lod and partition[rect] == tree_depth:
			_set_near_ring(patch, split_rects.has(rect))
		if patch.get_instance_shader_parameter("patch_segments") != Vector2(grid):
			patch.set_instance_shader_parameter("patch_segments", Vector2(grid))
		if patch.get_instance_shader_parameter("edge_strides") != encoded:
			patch.set_instance_shader_parameter("edge_strides", encoded)

## Give both sides of every shared edge the same number of intervals. Returns the intervals on the left, right, upper
## and lower edge of each leaf.
func _match_grid_edges(counts: Dictionary[Rect2, Vector2i]) -> Dictionary[Rect2, Vector4]:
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
	return edge_counts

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

#endregion

#region Irregular grids (experimental)

## Store the distance falloff settings. Returns whether they changed.
func _update_distance_settings() -> bool:
	var settings := Vector3(adaptive_density_falloff_start, adaptive_density_falloff_end, adaptive_minimum_density)
	if settings == adaptive_distance_settings:
		return false
	adaptive_distance_settings = settings
	return true

## Remember the camera once it moved or turned enough to matter, or always with [param force].
## Returns whether it was updated.
func _track_view(camera: Camera3D, force: bool) -> bool:
	var pose := camera.global_transform
	var projection := camera.get_camera_projection()
	var scale_px := get_viewport().scaling_3d_scale
	var viewport_size := get_viewport().get_visible_rect().size * scale_px
	if not (force or adaptive_projection != projection or adaptive_viewport_size != viewport_size
			or adaptive_camera_transform.origin.distance_squared_to(pose.origin) > 0.0144
			or adaptive_camera_transform.basis.z.dot(pose.basis.z) < 0.99985
			or adaptive_camera_transform.basis.y.dot(pose.basis.y) < 0.99985):
		return false
	adaptive_camera_transform = pose
	adaptive_projection = projection
	adaptive_scale = scale_px
	adaptive_viewport_size = viewport_size
	adaptive_frustum = camera.get_frustum()
	adaptive_frustum_inside = pose.origin - pose.basis.z * (camera.near + camera.far) * 0.5
	return true

## Fit the grid's product to projected area and its aspect ratio to the
## projected X/Z axes. Use the clipped polygon so the near plane stays finite.
func _adaptive_grid_counts(camera: Camera3D, rect: Rect2, level: int, old: Vector2i) -> Vector2i:
	var size := rect.size * metres
	var lo := (rect.position - Vector2.ONE * 0.5) * metres
	var hi := lo + size
	var height := SNOW_MAX_HEIGHT * 0.5
	var poly := PackedVector3Array([
		from_snow(Vector3(lo.x, height, lo.y)), from_snow(Vector3(hi.x, height, lo.y)),
		from_snow(Vector3(hi.x, height, hi.y)), from_snow(Vector3(lo.x, height, hi.y))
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
	var screen_pixels := minf(absf(screen_area) * 0.5 / area_fraction, adaptive_viewport_size.x * adaptive_viewport_size.y * 2.0)
	var px := camera.unproject_position(center)
	var step := 0.005
	var dx := camera.unproject_position(center + global_basis.x * size.x * step).distance_to(px)
	var dz := camera.unproject_position(center + global_basis.z * size.y * step).distance_to(px)
	var aspect := clampf(dx / maxf(dz, 0.001), 0.0625, 16.0)
	var vertex_count := screen_pixels * _patch_density(lo, hi, height)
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

## Keep experimental axes resident even when the atlas cap falls between buckets.
func _limit_axis(count: int, available: int, minimum: int) -> int:
	if count <= available:
		return count
	return GRID_AXES[GRID_AXES.bsearch(maxi(available, minimum), false) - 1]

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
	var distance := eye.distance_to(from_snow(nearest))
	var t := clampf((distance - start) / (end - start), 0.0, 1.0)
	var weight := t * end / lerpf(maxf(start, 1.0), end, t)
	return lerpf(adaptive_vertices_per_pixel, minf(adaptive_minimum_density, adaptive_vertices_per_pixel), weight)

#endregion
