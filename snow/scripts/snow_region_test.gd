extends Node3D
## Standalone debug regression. GPU readback is deliberately limited to this test.

## Compare all seven mip levels against whole-atlas dispatches with a fixed time step.
func _ready() -> void:
	if not OS.is_debug_build():
		push_error("Run the snow region test in a debug build.")
		get_tree().quit(1)
		return
	var gpu := SnowComputeManager
	gpu.set_process(false)
	var side := gpu.atlas_resolution
	var bytes := 0
	for mip in gpu.MIP_LEVELS:
		bytes += (side >> mip) * (side >> mip)
	var reference := {}
	for enabled in [false, true]:
		gpu.regional_updates = enabled
		gpu._create_atlas(0.0)
		for frame in 26:
			_queue_frame(frame)
			gpu._process(1.0 / 60.0)
			var area := 0
			for i in gpu.regions.size():
				var rect := gpu.regions[i]
				area += rect.get_area()
				for j in i:
					assert(not rect.intersects(gpu.regions[j]))
			if enabled and frame == 3:
				assert(area == 128 * 128)
			if frame in [16, 19, 22]:
				assert(area == side * side)
			await get_tree().process_frame
			# Moving stamps can settle independently. Compare those only after idle.
			if frame in [3, 4, 5, 6, 7, 8, 15, 18, 21, 24]:
				var data := gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
				assert(data.size() == bytes)
				var digest := HashingContext.new()
				digest.start(HashingContext.HASH_SHA256)
				digest.update(data)
				var checksum := digest.finish()
				if enabled:
					assert(reference[frame] == checksum, "Mip mismatch on frame %d" % frame)
				else:
					reference[frame] = checksum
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
