extends Node3D
## Checks fields with rounded corners: what is drawn, what can be walked on, and the math of the outline agree. Also checks
## that a field without rounding keeps all four corners.
##
## It needs a renderer. Add [code]-- out=FOLDER[/code] to save the pictures it compares.

const Outline = preload("snow_outline.gd")
const Snow = preload("../scenes/unified_snow.tscn")

## Size of the field in metres. Not square, so that swapped axes show.
const METRES := Vector2(8, 6)
## Depth of its snow in metres.
const DEPTH := 1.0
## Turn of the field in degrees, so that nothing relies on world axes.
const TURN := 30.0
## Radii to check in metres. The last one is more than the field has room for.
const RADII: Array[float] = [0.0, 1.0, 2.5, 9.0]
## Heights in metres at which the drawn snow is cut to see how wide it is there.
const CUTS: Array[float] = [0.02, 0.3, 0.7]
## Height of the camera in metres. From far away the mesh is coarser, and its edges are too.
const CAMERA_HEIGHT := 8.0
## Frames to wait before a picture. The mesh gets finer and the drawn snow eases to its height in that time.
const SETTLE_FRAMES := 40
## Side of the pictures in pixels, and the metres that they show.
const PICTURE_PX := 240
const PICTURE_M := 12.0
## How far the drawn outline may be off, in metres.
const DRAWN_ERROR_M := 0.15
## Width in metres of the edge of a field without rounding. The snow falls to the base there within one cell, and how wide
## a cell is depends on the mesh, so its height is not checked.
const SQUARE_EDGE_M := 0.36
## The collision has a sample every 25 cm, so its slope at a corner is a little off, in metres of height.
const COLLISION_ERROR_M := 0.17

var _view := SubViewport.new()
var _camera := Camera3D.new()
var _failures := 0
var _folder := ""

func _ready() -> void:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("out="):
			_folder = argument.trim_prefix("out=")
	_make_view()
	for radius in RADII:
		await _check_radius(radius)
	print("Snow outline checks passed" if _failures == 0 else "Snow outline checks FAILED: %d" % _failures)
	get_tree().quit(mini(_failures, 1))

## A picture from straight above, without perspective, on a magenta background.
func _make_view() -> void:
	_view.size = Vector2i.ONE * PICTURE_PX
	_view.own_world_3d = true
	_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(_view)
	var sky := Environment.new()
	sky.background_mode = Environment.BG_COLOR
	sky.background_color = Color.MAGENTA
	sky.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	sky.ambient_light_color = Color.WHITE
	_camera.environment = sky
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = PICTURE_M
	_camera.near = 0.05
	_camera.rotation.x = -PI * 0.5
	_view.add_child(_camera)

# ============ MAIN: check one field ============

func _check_radius(radius: float) -> void:
	SnowComputeManager._create_atlas(1.0 - DEPTH / 2.0)
	var field := Snow.instantiate()
	field.metres = METRES
	field.corner_radius = radius
	field.snap_border = true
	field.rotation_degrees.y = TURN
	_view.add_child(field)
	field.reset_collision_heights(1.0 - DEPTH / 2.0)
	await get_tree().physics_frame
	await get_tree().physics_frame
	_check_collision(field, radius)
	for cut in CUTS:
		await _check_drawn(field, radius, cut)
	_check_baked_mesh(field, radius)
	field.free()
	await get_tree().process_frame

## Height that the snow should have at [param place] on the field.
func _expected(place: Vector2, radius: float) -> float:
	if radius > 0.0:
		return DEPTH * Outline.share(place, METRES, Outline.usable_radius(METRES, radius))
	return DEPTH if Outline.distance(place, METRES, 0.0) > 0.0 else 0.0

func _check_collision(field: Node3D, radius: float) -> void:
	var space := field.get_world_3d().direct_space_state
	var worst := 0.0
	var beyond := 0
	for z in range(-35, 36):
		for x in range(-45, 46):
			var place := Vector2(x, z) * 0.1 + Vector2(0.013, 0.021)
			var top: Vector3 = field.to_global(Vector3(place.x, 5.0, place.y))
			var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(top, top + Vector3.DOWN * 5.5, 0xffffffff))
			var usable := Outline.usable_radius(METRES, radius)
			if hit.is_empty():
				_expect(Outline.distance(place, METRES, usable) < 0.0, "radius %s: nothing to stand on at %s" % [radius, place])
				continue
			if radius > 0.0 or Outline.distance(place, METRES, 0.0) > SQUARE_EDGE_M:
				worst = maxf(worst, absf(hit.position.y - _expected(place, radius)))
			beyond += int(Outline.distance(place, METRES, usable) < -0.36)
	_expect(worst < COLLISION_ERROR_M, "radius %s: the collision is off by %.3f m" % [radius, worst])
	_expect(beyond == 0, "radius %s: collision beyond the outline at %d places" % [radius, beyond])

## Everything below [param cut] metres lies behind the far plane, so the picture shows how wide the snow is there.
func _check_drawn(field: Node3D, radius: float, cut: float) -> void:
	_camera.position.y = CAMERA_HEIGHT
	_camera.far = CAMERA_HEIGHT - cut
	for i in SETTLE_FRAMES:
		await RenderingServer.frame_post_draw
	var picture := _view.get_texture().get_image()
	if not _folder.is_empty():
		picture.save_png("%s/r%.1f_cut%.1f.png" % [_folder, radius, cut])
	var wrong := 0
	for y in PICTURE_PX:
		for x in PICTURE_PX:
			var seen := (Vector2(x, y) + Vector2.ONE * 0.5) / PICTURE_PX * PICTURE_M - Vector2.ONE * PICTURE_M * 0.5
			var local: Vector3 = field.to_local(Vector3(seen.x, 0.0, seen.y))
			var place := Vector2(local.x, local.z)
			var color := picture.get_pixel(x, y)
			var is_snow := not (color.r > 0.6 and color.b > 0.6 and color.g < 0.3)
			if is_snow != (_expected(place, radius) > cut) and not _is_near_edge(place, radius, cut):
				wrong += 1
	_expect(wrong == 0, "radius %s, cut at %s m: %d pixels differ from the outline" % [radius, cut, wrong])

## The surface for the lightmap baker leaves the corners out and keeps the lightmap coordinates of the whole plane.
func _check_baked_mesh(field: Node3D, radius: float) -> void:
	field._update_editor_mesh()
	var usable := Outline.usable_radius(METRES, radius)
	var mesh: Mesh = field.snow_mesh.mesh
	var points := mesh.get_faces()
	var area := 0.0
	for i in range(0, points.size(), 3):
		area += (points[i + 2] - points[i]).cross(points[i + 1] - points[i]).y * 0.5
	var wanted := METRES.x * METRES.y - (4.0 - PI) * usable * usable
	_expect(absf(area - wanted) < 0.1, "radius %s: the baked surface has %.2f m² instead of %.2f" % [radius, area, wanted])
	_expect(mesh.lightmap_size_hint == field.editor_plane.lightmap_size_hint, "radius %s: another lightmap size" % radius)
	var arrays := mesh.surface_get_arrays(0)
	var padding: Vector2 = field.editor_plane.get_mesh_arrays()[Mesh.ARRAY_TEX_UV2][0]
	for i in arrays[Mesh.ARRAY_VERTEX].size():
		var place: Vector3 = arrays[Mesh.ARRAY_VERTEX][i]
		var uv2 := (Vector2.ONE * 0.5 + Vector2(place.x, place.z) / METRES) * padding
		_expect(uv2.distance_to(arrays[Mesh.ARRAY_TEX_UV2][i]) < 0.001, "radius %s: lightmap coordinate at %s" % [radius, place])

## Whether the snow crosses [param cut] close to [param place].
func _is_near_edge(place: Vector2, radius: float, cut: float) -> bool:
	var above := 0
	var reach := DRAWN_ERROR_M if radius > 0.0 else SQUARE_EDGE_M
	for step in 8:
		above += int(_expected(place + Vector2.from_angle(step * TAU / 8.0) * reach, radius) > cut)
	return above > 0 and above < 8

func _expect(passed: bool, what: String) -> void:
	if not passed:
		_failures += 1
		if _failures < 20:
			print("FAILED: ", what)
