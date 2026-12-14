extends Snow_Tile
## One axis-aligned snow body. Mesh LOD and collision partitions are independent.

## Local X/Z dimensions in metres. Use multiples of the collision spacing.
@export var metres := Vector2(96, 96)
## Pixel origin and size in the shared atlas. Zero size reserves the entire atlas.
@export var pixels := Rect2i()
## Force the outer row of vertices and collision samples to the base plane.
@export var snap_border := false
## Source shader parameters are copied once, including custom art settings.
@export var source_material: ShaderMaterial = preload("../snow meshes/snow-shader-material.tres")
## Maximum quadtree splits. Zero gives a single rectangular snippet.
@export_range(0, 7) var levels := 4
## Number of intervals along each edge of a leaf.
@export_range(8, 128, 8) var segments := 64
## Uniform spacing of collision samples in metres.
@export var spacing := 0.25
## Maximum number of intervals along a collision chunk edge.
@export_range(4, 512) var chunk_cells := 32

## Dimensions in intervals. The shared grid includes one extra row and column.
var cells: Vector2i
## Atlas origin and span in normalized UV coordinates.
var region: Rect2
## Per-body copy shared by its leaf meshes.
var material: ShaderMaterial
## Pooled render nodes indexed by traversal order.
var patches: Array[MeshInstance3D] = []
## One reusable plane per subdivision depth.
var planes: Array[PlaneMesh] = []
## Normalized leaf rectangles in pool order, used to find coarser neighbours.
var leaves: Array[Rect2] = []
## Number of visible leaves in this traversal.
var visible_count := 0
## Last camera location used to rebuild the tree, in body coordinates.
var focus := Vector3.INF
## Collision resources indexed by integer chunk coordinates.
var shapes: Dictionary[Vector2i, HeightMapShape3D] = {}
## Set of chunks awaiting one map_data assignment per physics tick.
var dirty: Dictionary[Vector2i, bool] = {}

## Validate the reservation before allocating physics or render resources.
func _ready() -> void:
	snow_mesh.hide()
	coliision.disabled = true
	set_physics_process(false)
	var side := SnowComputeManager.atlas_resolution
	var atlas := Rect2i(Vector2i.ZERO, Vector2i.ONE * side)
	if pixels.size == Vector2i.ZERO:
		pixels = atlas
	if not pixels.has_area() or not atlas.encloses(pixels):
		push_error("Snow rectangle outside atlas: %s" % pixels)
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
	material = source_material.duplicate()
	material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
	material.set_shader_parameter("max_height", SNOW_MAX_HEIGHT)
	material.set_shader_parameter("surface_bounds", Vector4(region.position.x, region.position.y, region.end.x, region.end.y))
	material.set_shader_parameter("snap_border", snap_border)
	material.set_shader_parameter("patch_segments", float(segments))
	material.set_shader_parameter("detail_repeats", metres / TILE_SIZE / region.size)
	for level in levels + 1:
		var plane := PlaneMesh.new()
		plane.size = metres / (1 << level)
		plane.subdivide_width = segments - 1
		plane.subdivide_depth = segments - 1
		planes.append(plane)
	if not no_collision:
		_build_shapes()
		TMP_CPU_heightmap_reset(0.0)
	SnowSurfaceManager.register_tile(self)
	set_physics_process(true)
	_update_tree()

## The shared grid already handles all boundaries.
func _on_all_tiles_ready() -> void:
	pass

## Reuse the body for raycasts while giving each chunk an independently writable shape.
func _build_shapes() -> void:
	snow_map_CPU.resize((cells.x + 1) * (cells.y + 1))
	for z in range(0, cells.y, chunk_cells):
		for x in range(0, cells.x, chunk_cells):
			var origin := Vector2i(x, z)
			var size := (cells - origin).min(Vector2i.ONE * chunk_cells)
			var shape := HeightMapShape3D.new()
			shape.map_width = size.x + 1
			shape.map_depth = size.y + 1
			var node := CollisionShape3D.new()
			node.shape = shape
			node.scale = Vector3.ONE * spacing
			var center := (Vector2(origin) + Vector2(size) * 0.5) * spacing - metres * 0.5
			node.position = Vector3(center.x, 0, center.y)
			add_child(node)
			shapes[origin / chunk_cells] = shape

## Convert normalized compression into physical metres, including the shared outer edge.
func TMP_CPU_heightmap_reset(value: float) -> void:
	snow_map_CPU.fill((1.0 - value) * SNOW_MAX_HEIGHT)
	pending_blizzard_accumulation = 0.0
	for key in shapes:
		dirty[key] = true
	_flush_shapes()

## Upload only changed chunks. The border samples belong to both adjacent shapes.
func _flush_shapes() -> void:
	for key in dirty:
		var shape := shapes[key]
		var origin := key * chunk_cells
		var data := PackedFloat32Array()
		data.resize(shape.map_width * shape.map_depth)
		for row in shape.map_depth:
			var z := origin.y + row
			for column in shape.map_width:
				var x := origin.x + column
				if snap_border and (x == 0 or z == 0 or x == cells.x or z == cells.y):
					continue
				data[row * shape.map_width + column] = snow_map_CPU[z * (cells.x + 1) + x] / spacing
		shape.map_data = data
	dirty.clear()

## Batch ambient snowfall to the collision cadence and update LOD only after camera motion.
func _physics_process(delta: float) -> void:
	ticks += 1
	if SnowSurfaceManager.blizzard_active and not no_collision:
		pending_blizzard_accumulation += SnowSurfaceManager.blizzard_accumulation_rate * delta * SNOW_MAX_HEIGHT
	if ticks % maxi(1, collision_update_ratio) == 0:
		_apply_weather()
		_flush_shapes()
	if ticks % 6 == 0:
		_update_tree()

## Apply outstanding ambient height before any new deformation.
func _apply_weather() -> void:
	if pending_blizzard_accumulation <= 0:
		return
	for i in snow_map_CPU.size():
		snow_map_CPU[i] = minf(SNOW_MAX_HEIGHT, snow_map_CPU[i] + pending_blizzard_accumulation)
	for key in shapes:
		dirty[key] = true
	pending_blizzard_accumulation = 0.0

## Map world X/Z to the entire body, independent of the current render tree.
func world_to_tile_uv(world_position: Vector3) -> Vector2:
	var point := to_local(world_position)
	return Vector2(point.x, point.z) / metres + Vector2.ONE * 0.5

## Convert body UV to normalized texture coordinates.
func local_to_atlas_uv(local_UV: Vector2) -> Vector2:
	return region.position + local_UV * region.size

## Preserve the public diameter convention and constrain writes to this reservation.
func GPU_snow_compression_event(local_uv: Vector2, radius: float, depth: float = 1.0, use_accumulate: bool = false) -> Error:
	SnowComputeManager.request_region_stamp(local_to_atlas_uv(local_uv), region.size * (0.5 * radius) / metres, depth, int(use_accumulate), pixels)
	return OK

## Integrate the storm rate once for both representations.
func on_accumulate_event(world_position: Vector3, radius: float, accumulation_intensity: float = 0.005, visualonly: bool = false, _is_large_event: bool = false) -> void:
	var amount := accumulation_intensity * get_physics_process_delta_time()
	var uv := world_to_tile_uv(world_position)
	GPU_snow_accumulation_event(uv, radius, amount)
	if not visualonly:
		CPU_queue_event_radial(uv, radius, amount, world_position, true, true)

## Apply an explosion once to the hit surface.
func on_explosion(world_position: Vector3, radius: float, depth: float, autodepth: bool = false) -> void:
	if autodepth:
		on_compression_event_auto_depth(world_position, depth, radius)
	else:
		on_compression_event(world_position, depth, radius)

## Evaluate the compute shader's radial profile directly at collision vertices.
## The inherited event API supplies normalized depth and diameter in metres.
func CPU_queue_event_radial(local_uv: Vector2, radius: float, depth: float, _global_pos: Vector3 = Vector3.ZERO, _disable_propagate: bool = false, accumulate: bool = false) -> void:
	if no_collision or radius <= 0 or depth <= 0:
		return
	_apply_weather()
	var center := local_uv * Vector2(cells)
	var reach := radius * 0.5 / spacing
	var first := Vector2i((center - Vector2.ONE * reach).ceil()).max(Vector2i.ZERO)
	var last := Vector2i((center + Vector2.ONE * reach).floor()).min(cells)
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var distance := center.distance_to(Vector2(x, z))
			if distance >= reach:
				continue
			var amount := clampf(depth * smoothstep(0.0, 1.0, 1.0 - distance / reach), 0.0, 1.0)
			var index := z * (cells.x + 1) + x
			if accumulate:
				snow_map_CPU[index] = minf(SNOW_MAX_HEIGHT, snow_map_CPU[index] + amount * SNOW_MAX_HEIGHT)
			else:
				snow_map_CPU[index] = minf(snow_map_CPU[index], (1.0 - amount) * SNOW_MAX_HEIGHT)
	var start := (first - Vector2i.ONE).max(Vector2i.ZERO) / chunk_cells
	var end := last.min(cells - Vector2i.ONE) / chunk_cells
	for z in range(start.y, end.y + 1):
		for x in range(start.x, end.x + 1):
			dirty[Vector2i(x, z)] = true

## Repartition after one metre of camera motion. Hide unused pool entries.
func _update_tree() -> void:
	var camera := get_viewport().get_camera_3d()
	var target := to_local(camera.global_position) if camera else Vector3.ZERO
	if focus.distance_squared_to(target) < 1.0:
		return
	focus = target
	leaves.clear()
	visible_count = 0
	_visit(Rect2(Vector2.ZERO, Vector2.ONE), 0)
	for i in visible_count:
		var rect := leaves[i]
		var step := rect.size.x * 0.501
		var center := rect.get_center()
		# Distances in fine edge intervals between consecutive coarse vertices.
		var strides := Vector4(
			_edge_stride(center + Vector2.LEFT * step, rect.size.x),
			_edge_stride(center + Vector2.RIGHT * step, rect.size.x),
			_edge_stride(center + Vector2.UP * step, rect.size.x),
			_edge_stride(center + Vector2.DOWN * step, rect.size.x))
		patches[i].set_instance_shader_parameter("edge_strides", strides)
	for i in range(visible_count, patches.size()):
		patches[i].hide()

## A coarser neighbour spans this entire edge. Finer neighbours stitch themselves.
func _edge_stride(point: Vector2, width: float) -> float:
	for rect in leaves:
		if rect.size.x > width and rect.has_point(point):
			return rect.size.x / width
	return 1.0

## Split near the camera using distance to the patch bounds in metres.
func _visit(rect: Rect2, level: int) -> void:
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	var size := rect.size * metres
	var gap := ((Vector2(focus.x, focus.z) - center).abs() - size * 0.5).max(Vector2.ZERO)
	if level < levels and gap.length_squared() + focus.y * focus.y < size.length_squared() * 0.5:
		for offset in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN, Vector2.ONE]:
			_visit(Rect2(rect.position + offset * rect.size * 0.5, rect.size * 0.5), level + 1)
		return
	if visible_count == patches.size():
		var node := MeshInstance3D.new()
		node.material_override = material
		node.extra_cull_margin = SNOW_MAX_HEIGHT
		node.gi_mode = snow_mesh.gi_mode
		add_child(node)
		patches.append(node)
	leaves.append(rect)
	var patch := patches[visible_count]
	visible_count += 1
	patch.mesh = planes[level]
	patch.position = Vector3(center.x, 0, center.y)
	patch.set_instance_shader_parameter("UV_local_coordinates", local_to_atlas_uv(rect.position))
	patch.set_instance_shader_parameter("patch_extent", rect.size * region.size)
	patch.set_instance_shader_parameter("lod_level", levels - level)
	patch.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if levels - level < SHADOW_quality else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	patch.show()
