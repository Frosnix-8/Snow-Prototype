extends Node3D
## Checks chunk collision updates, mesh quality and distance behavior.

## Run this scene in a debug build with the snow autoloads enabled.

## Compare identical storm and footprint streams across both scheduling modes.
func _ready() -> void:
	var field = preload("../scenes/unified_snow.tscn").instantiate()
	# Exact heights and schedules of plain stamps. snow_physics_test covers physical snow.
	field.physical = false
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
	var original_quality := SnowSurface.mesh_quality
	var atlas_rect: Rect2i = field.pixels
	for quality in [0, 1, 2, original_quality]:
		SnowSurface.mesh_quality = quality
		field.update_level_of_detail()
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
		field.update_level_of_detail()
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
	field.queue_collision_stamp(center, 24, 0.5)
	field.set_physics_process(true)
	for tick in 30:
		await get_tree().physics_frame
		if field.queued_edits.is_empty() and field.pending_shapes.is_empty():
			break
	field.set_physics_process(false)
	assert(field.queued_edits.is_empty() and field.published_heights[192 * 385 + 192] == 1.0)
	# Scoop hints must not bypass the upload budget or starve distant snow.
	field.reset_collision_heights(0.5)
	field.pending_snowfall = 0.1
	field._start_chunk_workers()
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
		field.reset_collision_heights(0.75)
		for i in 12:
			field.add_snow(Vector3.ZERO, 24.0, 0.002)
		field._start_chunk_workers()
		if threaded:
			assert(field.group_id >= 0)
		field.add_snow(Vector3.ZERO, 24.0, 20.0)
		field.publish_collision_now()
		var actual: float = field.published_heights[192 * 385 + 192]
		assert(is_equal_approx(actual, minf(2.0, 0.5 + 2.0 * 20.024 * 2.55 * field.get_physics_process_delta_time())))
		field.pending_snowfall = 0.1
		field.stamp_footstep(Vector3.ZERO)
		field.stamp_trail(Vector3(1, 0, 0))
		field.publish_collision_now()
		assert(field.queued_edits.is_empty())
		assert(field.shapes[Vector2i(3, 3)].map_data[-1] == field.shapes[Vector2i(4, 4)].map_data[0])
		if threaded:
			assert(field.published_heights == reference)
		else:
			reference = field.published_heights
	field.queue_collision_stamp(center, 24, 1)
	field._start_chunk_workers()
	field.reset_collision_heights(0.0)
	assert(field.group_id == -1 and field.queued_edits.is_empty())
	assert(field.published_heights[192 * 385 + 192] == 2.0)
	assert(SnowSurfaceManager.get_surfaces_in_radius(Vector3(47, 0, 0), 0.1).has(field))
	field.queue_collision_stamp(center, 1.0, 0.5)
	field.publish_collision_now()
	assert(field.published_heights[192 * 385 + 192] == 1.0)
	field.queue_collision_stamp(center, 24, 1)
	field._start_chunk_workers()
	field.free()

	# Non-square, partial final chunks, pinned edges and a shared interior corner.
	var snippet = preload("../scenes/unified_snow.tscn").instantiate()
	snippet.physical = false
	snippet.metres = Vector2(6, 10)
	snippet.chunk_cells = 16
	snippet.snap_border = true
	snippet.levels = 0
	add_child(snippet)
	camera.position = Vector3(0, 150, 0)
	snippet.update_level_of_detail()
	assert(snippet.root_lod == 5)
	camera.position = Vector3(0, 2, 0)
	snippet.update_level_of_detail()
	assert(snippet.root_lod == 0)
	snippet.queue_collision_stamp(Vector2(16.0 / 24, 0.4), 2.0, 0.5)
	snippet.pending_snowfall = 0.1
	snippet.publish_collision_now()
	assert(snippet.published_heights[0] == 0.0 and snippet.published_heights[-1] == 0.0)
	assert(is_equal_approx(snippet.published_heights[16 * 25 + 16], 1.1))
	assert(snippet.shapes[Vector2i.ZERO].map_data[-1] == snippet.shapes[Vector2i.ONE].map_data[0])
	# Turn the 6 × 10 m field by 30°. It has to be found at both ends of its long middle line, at the right distance from
	# its side, and no longer where one of its corners was before.
	snippet.rotation_degrees.y = 30.0
	for end: float in [-4.9, 4.9]:
		assert(SnowSurfaceManager.get_surfaces_in_radius(snippet.to_global(Vector3(0, 0, end)), 0.05).has(snippet))
	assert(not SnowSurfaceManager.get_surfaces_in_radius(snippet.global_position + Vector3(-2.9, 0, 4.9), 0.05).has(snippet))
	var beside: Vector3 = snippet.to_global(Vector3(4, 0, 0))
	assert(SnowSurfaceManager.get_surfaces_in_radius(beside, 1.1).has(snippet))
	assert(not SnowSurfaceManager.get_surfaces_in_radius(beside, 0.9).has(snippet))
	snippet.free()

	# Legacy storage must remain independently writable.
	var tile = preload("../scenes/snow-texture-redux.tscn").instantiate()
	add_child(tile)
	tile.reset_collision_heights(0.5)
	assert(tile.collision_grid.size() == 1024 and tile.collision_grid[0] == 2.0)
	tile.free()
	print("Snow chunk checks passed")
	get_tree().quit()
