extends Node3D
## Checks regional updates across queued frames.

## Standalone debug regression. GPU readback is deliberately limited to this test.

## Compare all seven mip levels against whole-atlas dispatches with a fixed time step.
func _ready() -> void:
	if not OS.is_debug_build():
		push_error("Run the snow region test in a debug build.")
		get_tree().quit(1)
		return
	var gpu := SnowComputeManager
	gpu.set_process(false)
	# Exact results of plain stamps. snow_physics_test covers physical snow.
	gpu.physical = false
	var side := gpu.atlas_resolution
	var bytes := 0
	for mip in gpu.MIP_LEVELS:
		bytes += 2 * (side >> mip) * (side >> mip)
	var reference := {}
	for enabled in [false, true]:
		gpu.regional_updates = enabled
		gpu._create_atlas(0.0)
		for frame in 26:
			_queue_frame(frame)
			gpu._process(1.0 / 60.0)
			var area: int = gpu.active_tiles * 64 * 64
			if enabled and frame == 3:
				assert(area == 128 * 128)
			if enabled and frame == 19:
				assert(area > 0 and area < side * side)
			if frame == 22:
				assert(area == 0 and gpu.snowfall_offset > 0.0)
			if frame == 16:
				assert(area == side * side)
			await get_tree().process_frame
			# Moving stamps can settle independently. Compare those only after idle.
			if frame in [3, 4, 5, 6, 7, 8, 15, 18, 21, 22, 24]:
				var data := gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
				assert(data.size() == bytes)
				if frame == 5:
					var centre := Vector2i(Vector2(0.313, 0.493) * side)
					assert(data.decode_half(2 * (centre.y * side + centre.x)) > 0.86)
				if frame == 8:
					# Mixed max/refill must apply in order near the clipped stamp.
					var centre := Vector2i(Vector2(0.45, 0.505) * side)
					assert(data.decode_half(2 * (centre.y * side + centre.x)) < 0.235)
				var digest := HashingContext.new()
				digest.start(HashingContext.HASH_SHA256)
				digest.update(data)
				var checksum := digest.finish()
				if enabled:
					assert(reference[frame] == checksum, "Mip mismatch on frame %d" % frame)
				else:
					reference[frame] = checksum
	await _check_offset()
	await _check_collision()
	print("Snow region checks passed at ", side)
	get_tree().quit()

## Cover one footprint, clipped rectangles, overlap, edges, motion, reset, fragmentation and weather.
func _queue_frame(frame: int) -> void:
	var gpu := SnowComputeManager
	gpu.ambient_accumulation_enabled = frame == 22
	match frame:
		3:
			gpu.request_stamp(Vector2(0.313, 0.493), 0.007, 0.9)
		6:
			gpu.request_region_stamp(Vector2(0.5, 0.5), Vector2(0.2, 0.03), 0.85,
					gpu.OP_MAX_COMPRESS, Rect2i(901, 1001, 1207, 1227))
			gpu.request_stamp(Vector2(0.45, 0.505), 0.025, 0.55, gpu.OP_ACCUMULATE)
			gpu.request_stamp(Vector2(0.98, 0.99), 0.04, 0.65)
			gpu.request_stamp(Vector2.ZERO, 0.02, 0.37)
		9, 10, 11, 12, 13:
			gpu.request_stamp(Vector2(0.21 + 0.04 * (frame - 9), 0.7), 0.077, 0.8)
		16:
			gpu._create_atlas(0.55)
		19:
			for i in 14:
				gpu.request_stamp(Vector2((i + 0.5) / 14.0, 0.4 + 0.2 * (i % 2)), 0.004, 0.9)

## Check full-depth edits after saturation, mixed operations, storm stop and rebase.
func _check_offset() -> void:
	var gpu := SnowComputeManager
	var side := gpu.atlas_resolution
	var pixel := (side / 2) * side + side / 2
	var uv := (Vector2.ONE * (side / 2) + Vector2.ONE * 0.5) / side
	gpu._create_atlas(0.5)
	gpu.publish_initial_atlas()
	gpu.ambient_accumulation_enabled = true
	gpu.ambient_accumulation_rate = 0.25
	gpu._process(3.0)
	assert(gpu.active_tiles == 0 and gpu.snowfall_offset == 0.75)
	gpu.ambient_accumulation_enabled = false
	gpu.request_stamp(uv, 0.01, 1.0)
	for i in 3:
		gpu._process(1.0 / 120.0)
		await get_tree().process_frame
	var data := gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
	assert(absf(data.decode_half(pixel * 2) - gpu.snowfall_offset - 1.0) < 0.001)
	gpu.request_stamp(uv, 0.01, 0.2, gpu.OP_ACCUMULATE)
	gpu.ambient_accumulation_enabled = true
	gpu._process(1.0)
	assert(gpu.snowfall_offset == 0.0)
	gpu.ambient_accumulation_enabled = false
	for i in 3:
		await get_tree().process_frame
		gpu._process(1.0 / 120.0)
	data = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
	assert(absf(data.decode_half(pixel * 2) - 0.55) < 0.001)
	assert(data.decode_half(0) == 0.0)
	gpu._create_atlas(0.5)
	assert(gpu.snowfall_offset == 0.0)

## Compare a published heightmap sample and the decoded display across a live storm.
func _check_collision() -> void:
	var field = preload("../scenes/unified_snow.tscn").instantiate()
	field.physical = false
	add_child(field)
	field.set_physics_process(false)
	var gpu := SnowComputeManager
	gpu._create_atlas(0.5)
	gpu.publish_initial_atlas()
	field.reset_collision_heights(0.5)
	var centre := Vector2(0.5, 0.5)
	var pos := Vector2i(field.local_to_atlas_uv(centre) * gpu.atlas_resolution)
	var index := pos.y * gpu.atlas_resolution + pos.x
	SnowSurfaceManager.activate_snow_storm(0.1)
	for phase in 3:
		if phase == 1:
			field.compress_by_depth(field.global_position, 0.8, 3.2)
		if phase == 2:
			SnowSurfaceManager.deactivate_snow_storm()
		for tick in 6:
			field._physics_process(1.0 / 60.0)
			gpu._process(1.0 / 60.0)
			await get_tree().process_frame
		field.publish_collision_now()
		var data := gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
		var rendered: float = (1.0 - clampf(data.decode_half(2 * index) - gpu.snowfall_offset, 0.0, 1.0)) * field.SNOW_MAX_HEIGHT
		var cell: Vector2i = field.cells / 2
		var physical: float = field.published_heights[cell.y * (field.cells.x + 1) + cell.x]
		print("Storm heights ", phase, " GPU ", rendered, " collision ", physical)
		assert(absf(physical - (1.02 if phase == 0 else 0.42)) < 0.001)
		assert(absf(rendered - physical) < 0.01)
	field.free()
