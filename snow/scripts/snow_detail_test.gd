extends Node3D
## Photographs and times the reconstruction of the snow surface at fixed views.
##
## Compare shader and grid changes with it: the same craters, trail and footprints are stamped on every run. Needs a
## rendering device and opens a window. Arguments follow a double dash:
## [code]out=/folder[/code] saves pictures, [code]field=arena[/code] or [code]field=room[/code] picks the field,
## [code]texels=455[/code] sets its atlas density in texels per square metre, [code]physical=0[/code] turns off rims,
## [code]wire=1[/code] adds wireframes, [code]normals=1[/code] adds the normal buffer and [code]frames=0[/code] skips the timing.
## [code]sun=8[/code] sets the height of the sun in degrees and [code]yaw=180[/code] its direction, here behind the marks.
## [code]scale=2[/code] renders more pixels. The GPU changes its clock between runs, so use
## [code]res://tests/snow_surface.tscn[/code] of the game for claims about cost.
## Pass [code]set:property=value[/code] to change any other property of the field before it is built.

## Scene of a snow field, the same that arenas use.
const FIELD := preload("../scenes/unified_snow.tscn")
## Share of the full two metres that lies there before the stamps.
const START := 0.7
## Name, eye and target of each view. Heights are above the ground, not above the snow.
const VIEWS: Array[Array] = [
	["crater", Vector3(0.7, 2.9, 3.6), Vector3(-1.2, 0.7, 1.6)],
	["prints", Vector3(2.2, 2.9, 5.0), Vector3(1.7, 0.9, 2.4)],
	["trail", Vector3(3.6, 3.0, 5.8), Vector3(5.2, 0.9, 1.5)],
	["middle", Vector3(2.5, 3.6, 15), Vector3(3, 0.6, 0)],
	["far", Vector3(-2, 5.0, 35), Vector3(3, 0.0, 0)],
]

## The field that gets the marks.
var field: Node3D
## Command line arguments after the double dash, by name. All of them are optional.
var arguments: Dictionary[String, String] = {}

## Build the field, stamp it, then photograph and time each view.
func _ready() -> void:
	for argument in OS.get_cmdline_user_args():
		if "=" in argument:
			arguments[argument.get_slice("=", 0)] = argument.get_slice("=", 1)
	get_viewport().scaling_3d_scale = float(arguments.get("scale", "1"))
	_build_field()
	_build_light()
	await get_tree().process_frame
	SnowSurfaceManager.reset_all_snow(START)
	SnowComputeManager.publish_initial_atlas()
	_stamp()
	await _settle()
	await _visit_views()
	print("SNOW DETAIL PASS")
	get_tree().quit()

#region Setup
## Create a field like the one of an arena or of a small room.
func _build_field() -> void:
	field = FIELD.instantiate()
	field.protect_density = true
	field.chunk_cells = 64
	if arguments.get("field", "arena") == "arena":
		field.metres = Vector2(82, 82)
		field.texels_per_square_metre = 455.0
		field.optimized_rendering = true
		field.adaptive_vertices_per_pixel = 0.0625
		field.regular_geomorph = false
		field.regular_intervals = 64
		field.lod_aggressiveness = 0.0
	else:
		field.metres = Vector2(14, 14)
		field.texels_per_square_metre = 300.0
	if arguments.has("texels"):
		field.texels_per_square_metre = float(arguments.texels)
	for argument in arguments:
		if argument.begins_with("set:"):
			field.set(argument.trim_prefix("set:"), str_to_var(arguments[argument]))
	add_child(field)
	SnowSurfaceManager.set_physical(arguments.get("physical", "1") == "1")

## Low sun, so that every bump of the surface shows.
func _build_light() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-float(arguments.get("sun", "24")), float(arguments.get("yaw", "62")), 0)
	sun.light_energy = 1.1
	sun.shadow_enabled = true
	add_child(sun)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.25, 0.33, 0.45)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.45, 0.55, 0.75)
	world.environment.ambient_light_energy = 0.35
	world.environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	add_child(world)

## Marks at their sizes in the game: ball craters, two walked trails with footprints, a crawled trench and lone footprints.
func _stamp() -> void:
	field.dig_crater(Vector3(-1, 1.5, 1.4), 2.6, 1.0)
	field.dig_crater(Vector3(-2.6, 1.6, 2.6), 1.5, 1.0)
	field.dig_crater(Vector3(-6, 1.4, -4), 5.0, 1.0)
	for side: float in [5.2, 12.0]:
		for i in 60:
			field.stamp_trail(_walk(side, i * 0.25), 0.6)
		for i in 20:
			var foot := _walk(side, i * 0.75) + Vector3(-0.3 if i % 2 else 0.3, 0, 0)
			field.compress_to_height(foot, 0.7, 0.7)
	for i in 14:
		field.stamp_trail(Vector3(1.6 + i * 0.4, 0, -2.4), 0.0, false, true)
	for i in 6:
		field.compress_to_height(Vector3(1.4 + (i % 2) * 0.6, 0, 4.2 - i * 0.75), 0.8, 0.7)

## Point on a winding path at [param distance] metres.
func _walk(side: float, distance: float) -> Vector3:
	return Vector3(side + sin(distance * 0.6) * 0.8, 0, 5.0 - distance)

## Wait until rims, collapses and the eased display come to rest.
## Snow slides for up to three seconds, whatever the frame rate, so a fixed number of frames is not enough.
func _settle() -> void:
	# The stamps are still queued until the manager runs.
	await _wait(10)
	while not SnowComputeManager.settling.is_empty() or not SnowComputeManager.tile_life.is_empty() \
			or SnowComputeManager.settle_frames_left > 0:
		await get_tree().process_frame
#endregion

#region ============ MAIN: views ============
## Photograph every view, then measure its GPU time.
func _visit_views() -> void:
	var camera := Camera3D.new()
	camera.fov = 70.0
	add_child(camera)
	camera.make_current()
	var folder: String = arguments.get("out", "")
	for view in VIEWS:
		if arguments.has("view") and arguments.view != view[0]:
			continue
		camera.look_at_from_position(view[1], view[2])
		await _wait(30)
		if not folder.is_empty():
			await _photograph(folder.path_join("%s.png" % view[0]))
			if arguments.has("wire"):
				await _photograph(folder.path_join("%s_wire.png" % view[0]), Viewport.DEBUG_DRAW_WIREFRAME)
			if arguments.has("normals"):
				await _photograph(folder.path_join("%s_normals.png" % view[0]), Viewport.DEBUG_DRAW_NORMAL_BUFFER)
		await _time_view(view[0], int(arguments.get("frames", "240")))

## Let [param frames] frames pass.
func _wait(frames: int) -> void:
	for i in frames:
		await get_tree().process_frame

## Save one picture, optionally in a debug view of the renderer.
func _photograph(path: String, mode := Viewport.DEBUG_DRAW_DISABLED) -> void:
	get_viewport().debug_draw = mode
	await _wait(4)
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(path)
	get_viewport().debug_draw = Viewport.DEBUG_DRAW_DISABLED
	await _wait(4)

## Print the median GPU milliseconds and the triangles of a view. It covers the whole viewport.
func _time_view(title: String, frames: int) -> void:
	if frames <= 0:
		return
	var viewport := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)
	await _wait(20)
	var times: Array[float] = []
	for i in frames:
		await get_tree().process_frame
		times.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport))
	times.sort()
	print("DETAIL %s gpu_ms=%.3f triangles=%d" % [title, times[times.size() / 2],
		RenderingServer.viewport_get_render_info(viewport, RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, RenderingServer.VIEWPORT_RENDER_INFO_PRIMITIVES_IN_FRAME)])
#endregion
