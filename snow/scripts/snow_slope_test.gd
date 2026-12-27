extends "snow_join_test.gd"
## Checks snow on sloping ground: it has to behave like level snow, only laid onto the slope.
##
## A turned field with a slope receives the edits of the game, and a level field of the same size receives them at the same
## places. Their heights above their own ground must agree, in the collision and in the atlas. Rays then find the solid
## snow where the slope puts it. It needs a rendering device and uses the fields and comparisons of
## [code]snow_join_test.gd[/code].

## Slopes in degrees along local X and local Z.
const SLOPES := [Vector2(0, -30), Vector2(12, 25), Vector2(0, 45)]
## Side of the fields in metres.
const SIDES := Vector2(12, 10)
## The sloped field is turned by this many degrees and stands this high.
const TURN_DEG := 35.0
const HEIGHT_M := 3.0
## Heights of both fields may differ by this much in metres, for the collision and for the atlas. Two level fields differ
## by 0.015 m in the atlas too, at a rim on the border, because they lie at other places in its tiles.
const SAME_M := Vector2(0.002, 0.02)
## Rays may miss the expected height by this much in metres. They fall between the samples, where the solid snow is made
## of triangles.
const RAY_M := 0.03

# ============ MAIN: compare sloped snow with level snow ============

func _ready() -> void:
	_gpu = SnowComputeManager
	_gpu.set_process(false)
	for slope: Vector2 in SLOPES:
		_first = _make_field(Vector3(0, HEIGHT_M, 0), SIDES, TURN_DEG, 1.0)
		_first.x_axis_shear = tan(deg_to_rad(slope.x))
		_first.z_axis_shear = tan(deg_to_rad(slope.y))
		_reference = _make_field(REFERENCE_AT, SIDES, 0.0, 1.0)
		await _enter_fields()
		_check_places(slope)
		for physical: bool in [false, true]:
			for edit: String in _slope_edits():
				await _run(_slope_edits()[edit], physical)
				_compare_ground("%s°, %s, %s" % [slope, "physical" if physical else "plain", edit])
		await _check_rays("%s°" % slope)
		await _free_fields()
	print("Snow slope checks passed" if _failures == 0 else "Snow slope checks FAILED: %d" % _failures)
	get_tree().quit(mini(_failures, 1))

## Every kind of edit, given in the coordinates of the snow. The second parameter is only there for [method _run].
func _slope_edits() -> Dictionary[String, Callable]:
	return {
		"crater": func(field: SnowSurface, _at: Vector3) -> void: field.dig_crater(field.from_snow(Vector3(2, 1, -1)), 4.0, 0.4),
		"crater at the border": func(field: SnowSurface, _at: Vector3) -> void: field.dig_crater(field.from_snow(Vector3(5.5, 1, 3)), 4.0, 1.0),
		"trail": func(field: SnowSurface, _at: Vector3) -> void:
			for i in 20:
				var place := field.from_snow(Vector3(i * 0.3 - 3.0, 0.4, i * 0.2 - 2.0))
				field.stamp_trail(place, place.y),
		"footprints": func(field: SnowSurface, _at: Vector3) -> void:
			for i in 7:
				var place := field.from_snow(Vector3(i * 0.7 - 2.1, 0.7, (i % 2) * 0.3))
				field.stamp_footstep(place, place.y),
		"scoop": func(field: SnowSurface, _at: Vector3) -> void:
			field.compress_to_height(field.from_snow(Vector3(-2, 2, 1)), field.from_snow(Vector3(-2, 0.3, 1)).y, 3.0, SnowSurface.StampMode.BOTH, 0.0),
		"added snow": func(field: SnowSurface, _at: Vector3) -> void:
			for i in 60:
				field.add_snow(field.from_snow(Vector3(1, 1, 1)), 5.0, 0.2),
	}

## Level fields hold nothing extra, and places survive the way to the snow and back.
func _check_places(slope: Vector2) -> void:
	_check(_first.is_sloped() and not _reference.is_sloped(), "Only one field slopes")
	_check(_reference.rises.is_empty() and _reference.ground_shear() == Transform3D.IDENTITY, "The level field knows no slope")
	var place := Vector3(3, 1.5, -2)
	_check(_first.to_snow(_first.from_snow(place)).is_equal_approx(place), "%s: places survive the way to the snow and back" % slope)
	_check(_first.from_snow(place).is_equal_approx(_first.global_transform * (_first.ground_shear() * place)), "%s: the drawn snow follows the slope" % slope)

## Compare every collision sample and the atlas at the same place of both fields.
func _compare_ground(title: String) -> void:
	var worst := Vector2.ZERO
	var changed := 0.0
	for i: int in _first.published_heights.size():
		var cell := Vector2i(i % (_first.cells.x + 1), i / (_first.cells.x + 1))
		var place: Vector2 = Vector2(cell) * _first.spacing - SIDES * 0.5
		var level := Vector2(_reference.published_heights[i], _drawn(_reference, _reference.from_snow(Vector3(place.x, 0, place.y))))
		var sloped := Vector2(_first.published_heights[i], _drawn(_first, _first.from_snow(Vector3(place.x, 0, place.y))))
		worst = worst.max((sloped - level).abs())
		changed = maxf(changed, absf(level.x - (1.0 - START) * 2.0) if cell == cell.clamp(Vector2i.ONE * 2, _first.cells - Vector2i.ONE * 2) else 0.0)
	print("SLOPE %-55s worst %.4f m collision, %.4f m atlas" % [title, worst.x, worst.y])
	_check(changed > 0.1, title + ": the edit leaves a mark")
	_check(worst.x <= SAME_M.x and worst.y <= SAME_M.y, title + ": the same snow as on level ground")

## Rays from above hit the snow of the last edit at its height above the slope.
func _check_rays(title: String) -> void:
	await get_tree().physics_frame
	await get_tree().physics_frame
	var worst := 0.0
	for z in range(-7, 8):
		for x in range(-8, 9):
			var at := Vector3(x * 0.6, 0, z * 0.6)
			var top := _first.from_snow(at + Vector3.UP * 6.0)
			var hit := get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(top, top + Vector3.DOWN * 12.0))
			var height: float = _first.to_snow(hit.position).y if hit else INF
			worst = maxf(worst, absf(height - _ground(_first, _first.from_snow(at))))
	print("SLOPE %-55s rays off by at most %.3f m" % [title, worst])
	_check(worst <= RAY_M, title + ": the solid snow lies on the slope")
