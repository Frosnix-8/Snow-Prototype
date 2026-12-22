extends Node3D
## Detects gaps along adjoining snow boundaries.

## Move sideways at the demo speed and detect exposed background inside the field.
## Run with physics interpolation enabled and --fixed-fps 120 for two draws per tick.

## Small isolated view keeps readback independent of window size.
var view := SubViewport.new()
## Camera looking down far enough to keep all viewport edges within the field.
var camera := Camera3D.new()
## Count actual moves separately from rendered frames.
var steps := 0

## Use the five-level field from the reported case, including on-demand allocation.
func _ready() -> void:
	if not get_tree().physics_interpolation:
		push_error("Enable physics interpolation to exercise pooled patch transitions.")
		get_tree().quit(1)
		return
	view.size = Vector2i(240, 160)
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(view)
	var sky := Environment.new()
	sky.background_mode = Environment.BG_COLOR
	sky.background_color = Color.MAGENTA
	camera.environment = sky
	camera.position = Vector3(-23, 9, 12)
	camera.rotation.x = -0.85
	camera.fov = 55
	view.add_child(camera)
	var field = preload("../scenes/unified_snow.tscn").instantiate()
	field.levels = 5
	field.prewarm_per_level = 0
	field.snap_border = true
	view.add_child(field)
	for x in range(-18, 19, 6):
		field.on_explosion(Vector3(x, 0, 3), 5.0, 0.9)
	var sun := DirectionalLight3D.new()
	sun.rotation.x = -1.0
	view.add_child(sun)
	var holes := 0
	var frames := 0
	while steps < 230:
		await RenderingServer.frame_post_draw
		if steps < 4:
			continue
		frames += 1
		var frame := view.get_texture().get_image()
		if _has_gap(frame):
			holes += 1
	print("Interpolation ", get_tree().physics_interpolation, " frames ", frames, " holes ", holes)
	get_tree().quit(int(holes > 0 or frames == 0))

## The entire frustum hits snow. Any magenta pixel indicates missing geometry.
func _has_gap(frame: Image) -> bool:
	for y in view.size.y:
		for x in view.size.x:
			var color := frame.get_pixel(x, y)
			if color.r > 0.6 and color.b > 0.6 and color.g < 0.3:
				return true
	return false

## Translate at twelve metres per second without disturbing the surface.
func _physics_process(delta: float) -> void:
	steps += 1
	camera.position.x += 12.0 * delta
