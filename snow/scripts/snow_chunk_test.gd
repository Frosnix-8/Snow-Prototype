extends Node3D
## Checks chunk collision updates, mesh quality and distance behavior.

## Run this scene in a debug build with the snow autoloads enabled.

## Compare identical storm and footprint streams across both scheduling modes.
func _ready() -> void:
	var field = preload("../scenes/unified_snow.tscn").instantiate()
	add_child(field)
	field.set_physics_process(false)
	await get_tree().physics_frame
	var camera := Camera3D.new()
	add_child(camera)
	camera.make_current()
	# Equivalent world-space density, independent of rectangular leaf size.
	var snow = field.get_script()
	for quality in 3:
		var count := 32 << quality
		assert(snow.leaf_segments(Vector2(6, 6), 1080, quality) == Vector2i.ONE * count)
		assert(snow.leaf_segments(Vector2(3, 6), 2160, quality) == Vector2i(1, 2) * count)
	var original_quality := Snow_Tile.mesh_quality
	var atlas_rect: Rect2i = field.pixels
	for quality in [0, 1, 2, original_quality]:
		Snow_Tile.mesh_quality = quality
		field.LOD_mesh_update()
		assert(field.pixels == atlas_rect)
		assert(field.tree_depth == mini(4, 3 + quality))
		assert(field.partition.values().max() == field.tree_depth)
		for plane: PlaneMesh in field.planes:
			assert(plane.subdivide_width + 1 == field.segments.x)
			assert(plane.subdivide_depth + 1 == field.segments.y)
	var reserve: int = field.patches.size()
	for x in range(-48, 49, 2):
		var previous: Dictionary = field.active.duplicate()
		camera.position = Vector3(x, 9, 12)
		field.LOD_mesh_update()
		var area := 0.0
		for rect: Rect2 in field.leaves:
			area += rect.get_area()
			if previous.has(rect):
				assert(previous[rect] == field.active[rect])
			for direction: Vector2 in [Vector2.LEFT, Vector2.RIGHT, Vector2.UP, Vector2.DOWN]:
				var point := rect.get_center() + direction * rect.size.x * 0.501
				var stride := 1.0
				for other: Rect2 in field.leaves:
					if other.has_point(point):
						stride = maxf(1.0, other.size.x / rect.size.x)
						break
				assert(field._edge_stride(point, rect.size.x) == stride)
		assert(area == 1.0 and field.patches.size() == reserve)
	var center := Vector2(0.5, 0.5)
	field.CPU_queue_event_radial(center, 24, 0.5)
	field.set_physics_process(true)
	for tick in 30:
		await get_tree().physics_frame
		if field.queued_events.is_empty() and field.pending_shapes.is_empty():
			break
	field.set_physics_process(false)
	assert(field.queued_events.is_empty() and field.snow_map_CPU[192 * 385 + 192] == 1.0)
	# Scoop hints must not bypass the upload budget or starve distant snow.
	field.TMP_CPU_heightmap_reset(0.5)
	field.pending_blizzard_accumulation = 0.1
	field._dispatch()
	var count: int = field.pending_shapes.size()
	var near_key := Vector2i(6, 6)
	var far_key := Vector2i.ZERO
	for turn in field.BACKGROUND_INTERVAL:
		field.prioritize_scoop(Vector3(30, 0, 30))
		if turn == 0:
			assert(field.pending_shapes.size() == count)
		field._publish_background_shapes()
		if turn == 0:
			assert(field.pending_shapes.size() == count - 1)
			assert(not field.pending_shapes.has(near_key))
			assert(field.pending_shapes.has(far_key))
		field.pending_shapes[near_key] = true
	assert(not field.pending_shapes.has(far_key))
	var reference := PackedFloat32Array()
	for threaded in [false, true]:
		field.use_thread = threaded
		field.TMP_CPU_heightmap_reset(0.75)
		for i in 12:
			field.on_accumulative_exposion(Vector3.ZERO, 24.0, 0.002)
		field._dispatch()
		if threaded:
			assert(field.group_id >= 0)
		field.on_accumulative_explosion(Vector3.ZERO, 24.0, 20.0)
		field.CPU_collision_update()
		var actual: float = field.snow_map_CPU[192 * 385 + 192]
		assert(is_equal_approx(actual, minf(2.0, 0.5 + 2.0 * 20.024 * 2.55 * field.get_physics_process_delta_time())))
		field.pending_blizzard_accumulation = 0.1
		field.on_player_step(Vector3.ZERO)
		field.on_player_move(Vector3(1, 0, 0))
		field.CPU_important_update = true
		field._physics_process(0.0)
		assert(field.queued_events.is_empty())
		assert(field.shapes[Vector2i(3, 3)].map_data[-1] == field.shapes[Vector2i(4, 4)].map_data[0])
		if threaded:
			assert(field.snow_map_CPU == reference)
		else:
			reference = field.snow_map_CPU
	field.CPU_queue_event_radial(center, 24, 1)
	field._dispatch()
	field.TMP_CPU_heightmap_reset(0.0)
	assert(field.group_id == -1 and field.queued_events.is_empty())
	assert(field.snow_map_CPU[192 * 385 + 192] == 2.0)
	assert(SnowSurfaceManager.get_tiles_in_radius(Vector3(47, 0, 0), 0.1).has(field))
	field.CPU_snow_compression_event(center, 1.0, 0.5)
	assert(field.snow_map_CPU[192 * 385 + 192] == 1.0)
	field.CPU_queue_event_radial(center, 24, 1)
	field._dispatch()
	field.free()

	# Non-square, partial final chunks, pinned edges and a shared interior corner.
	var snippet = preload("../scenes/unified_snow.tscn").instantiate()
	snippet.metres = Vector2(6, 10)
	snippet.chunk_cells = 16
	snippet.snap_border = true
	snippet.levels = 0
	add_child(snippet)
	camera.position = Vector3(0, 150, 0)
	snippet.LOD_mesh_update()
	assert(snippet.root_lod == 5)
	camera.position = Vector3(0, 2, 0)
	snippet.LOD_mesh_update()
	assert(snippet.root_lod == 0)
	snippet.CPU_snow_compression_event(Vector2(16.0 / 24, 0.4), 2.0, 0.5)
	snippet.pending_blizzard_accumulation = 0.1
	snippet.CPU_force_blizzard_collisions_update()
	assert(snippet.snow_map_CPU[0] == 0.0 and snippet.snow_map_CPU[-1] == 0.0)
	assert(is_equal_approx(snippet.snow_map_CPU[16 * 25 + 16], 1.1))
	assert(snippet.shapes[Vector2i.ZERO].map_data[-1] == snippet.shapes[Vector2i.ONE].map_data[0])
	snippet.free()

	# Legacy storage must remain independently writable.
	var tile = preload("../scenes/snow-texture-redux.tscn").instantiate()
	add_child(tile)
	tile.TMP_CPU_heightmap_reset(0.5)
	assert(tile.snow_map_CPU.size() == 1024 and tile.snow_map_CPU[0] == 2.0)
	tile.free()
	print("Snow chunk checks passed")
	get_tree().quit()
