extends "snow_physics_test.gd"
## Checks painted maximum depths: nothing raises limited snow above them, neither on the screen nor in the collision.
##
## Needs a rendering device. It uses the scenario runner and the comparisons of [code]snow_physics_test.gd[/code].
## [code]-- cost=1[/code] also prints what holding the limits costs on the GPU while snow falls.

## The painted snow is one metre deep.
const PAINTED_M := 1.0
## Shallow snow, as under a roof. Its corners lie on the grid of the limits.
const SHALLOW := Rect2(-6, -6, 12, 12)
const SHALLOW_M := 0.3
## A spot that always stays bare.
const BARE := Rect2(14, -4, 6, 6)
## A limit above the painted snow, which only snowfall reaches.
const HIGH := Rect2(-20, -4, 6, 6)
const HIGH_M := 1.5
## Limited snow may exceed its limit by this much, from the rounding of the displayed atlas.
const TOLERANCE_M := 0.003

## Maximum depth of every collision vertex in metres.
var limits := PackedFloat32Array()

## Run the scenarios with limits, then compare a field without them to one that never had any.
func _ready() -> void:
	gpu = SnowComputeManager
	gpu.set_process(false)
	field = FIELD.instantiate()
	field.use_thread = false
	add_child(field)
	field.set_physics_process(false)
	await get_tree().process_frame
	_check_file()
	await _check_without_limits()
	_paint(true)
	await _check_start()
	await _check_edits()
	await _check_storms()
	await _check_levelled_snow()
	if not _argument("cost").is_empty():
		_measure_storm()
	await _check_release()
	if failures == 0:
		print("Snow limit checks passed")
	get_tree().quit(int(failures > 0))

## A match starts from the painted snow, without drifts.
func _reset() -> void:
	SnowSurfaceManager.reset_drifted_snow(FastNoiseLite.new(), 1.0, 0.0)

## Give the field a painted file, with or without the limits of this test.
func _paint(limited: bool) -> void:
	var map := SnowMap.new()
	var grid := SnowMap.grid_for(field.metres)
	var heights := PackedFloat32Array()
	heights.resize(grid.x * grid.y)
	heights.fill(PAINTED_M)
	map.write_heights(heights, grid, field.metres)
	limits.resize(field.published_heights.size())
	limits.fill(SnowMap.MAX_HEIGHT_M)
	if limited:
		grid = SnowMap.grid_for(field.metres, SnowMap.LIMIT_DENSITY)
		map.write_limits(_draw_limits(grid), grid)
		limits = SnowMap.resample(map.read_limits(), grid, field.cells + Vector2i.ONE)
	var path := "user://snow_limit_test_%s.res" % limited
	_check(ResourceSaver.save(map, path) == OK, "The painted snow is saved")
	field.starting_snow = path

## The limits of the three spots on [param grid].
func _draw_limits(grid: Vector2i) -> PackedFloat32Array:
	var result := PackedFloat32Array()
	for z in grid.y:
		for x in grid.x:
			var at: Vector2 = Vector2(x, z) / SnowMap.LIMIT_DENSITY - field.metres * 0.5
			var limit := SnowMap.MAX_HEIGHT_M
			for spot: Array in [[SHALLOW, SHALLOW_M], [BARE, 0.0], [HIGH, HIGH_M]]:
				if (spot[0] as Rect2).grow(0.01).has_point(at):
					limit = spot[1]
			result.append(limit)
	return result

## Limits survive the file, and a damaged file is refused.
func _check_file() -> void:
	var map := SnowMap.new()
	var heights := PackedFloat32Array([1.0, 1.0, 1.0, 1.0])
	map.write_heights(heights, Vector2i(2, 2), Vector2.ONE)
	_check(not map.has_limits() and map.read_limits().is_empty(), "A new map has no limits")
	map.write_limits(PackedFloat32Array([2.0, 0.5, 0.0, 1.25]), Vector2i(2, 2))
	_check(map.has_limits() and map.read_limits() == PackedFloat32Array([2.0, 0.5, 0.0, 1.25]), "Limits survive the file")
	_check(map.find_problem(Vector2.ONE).is_empty(), "A map with limits can be used")
	map.limit_picture.resize(20)
	_check(not map.find_problem(Vector2.ONE).is_empty(), "Damaged limits are reported")
	map.write_limits(PackedFloat32Array([2.0, 2.0, 2.0, 2.0]), Vector2i(2, 2))
	_check(not map.has_limits(), "A map that limits nothing carries no limits")

## Fields without limits take none of the new steps.
func _check_without_limits() -> void:
	_paint(false)
	await _run(_everything)
	_compare("no limits")
	_check(gpu.limited_tiles.is_empty() and not gpu.limit_set.is_valid(), "The atlas has no limits to hold")
	for key: Vector2i in field.chunks:
		_check(field.chunks[key].limits.is_empty(), "Chunk %s has no limits" % key)

## The first picture of a match already respects the limits.
func _check_start() -> void:
	await _run(func() -> void: pass, 1)
	_check_limits("the start")
	for place: Array in [[SHALLOW, SHALLOW_M], [BARE, 0.0], [HIGH, PAINTED_M]]:
		var middle := (place[0] as Rect2).get_center()
		_check(absf(_ground(middle) - place[1]) < 0.001, "Collision starts at %.2f m, not %.2f" % [place[1], _ground(middle)])
		_check(absf(_drawn(middle) - place[1]) < TOLERANCE_M, "The atlas starts at %.2f m, not %.2f" % [place[1], _drawn(middle)])
	_check(absf(_ground(Vector2(0, 20)) - PAINTED_M) < 0.001, "Snow outside keeps its height")

## Craters, trails, rims, slides and refills.
func _check_edits() -> void:
	await _run(_everything)
	_check_limits("edits")
	_compare("limited edits")
	_check(_ground(Vector2(0, 3)) < 0.05 and _drawn(Vector2(0, 3)) < 0.05, "Players still dig in shallow snow")
	_check(_drawn(Vector2(-3, -3)) > SHALLOW_M - 0.01, "Untouched shallow snow stays")

## Something of everything that moves snow, inside the spots and across their borders.
func _everything() -> void:
	field.compress_by_depth(Vector3(0, 0, 3), 1.0, 4.0)
	field.compress_by_depth(Vector3(7.5, 0, 0), 1.0, 4.0)
	field.compress_by_depth(Vector3(17, 0, 3.5), 1.0, 4.0)
	field.dig_crater(Vector3(-13.5, 1, 0), 4.8, 1.4, true)
	# Piles from a ball that adds snow, on shallow snow and on the bare spot.
	field.dig_crater(Vector3(-4, 1, 4), 4.8, -1.4, true)
	field.dig_crater(Vector3(16, 1, -1), 4.8, -1.4, true)
	for i in 20:
		field.compress_by_depth(Vector3(-8 + i * 0.4, 0, -5), 0.9, 0.7)

## Snowfall fills holes up to the limit and no higher, at the rate of a match, of a fast storm, and past the point where
## the atlas starts counting its snowfall from zero again.
func _check_storms() -> void:
	for storm: Array in [[0.005, 240], [0.1, 240], [0.5, 200]]:
		var rate: float = storm[0]
		_reset()
		_everything()
		_blow(rate)
		for i in int(storm[1]):
			field._physics_process(1.0 / 60.0)
			gpu._process(1.0 / 60.0)
			if i % 20 == 19:
				await get_tree().process_frame
				field.publish_collision_now()
				atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
				_check_limits("a storm of %s, frame %d" % [rate, i])
		# The atlas lowers limited snow ahead of the snowfall, by 4 mm in a match and more in a faster storm.
		var lead: float = gpu._limit_lead(rate / 60.0) * SnowMap.MAX_HEIGHT_M
		var drawn := _drawn(Vector2(-3, -3))
		_check(SHALLOW_M - drawn < lead + TOLERANCE_M, "A storm of %s draws limited snow at %.3f m" % [rate, drawn])
		_blow(0.0)
		if rate == 0.5:
			_check(absf(_ground(Vector2(0, 3)) - SHALLOW_M) < 0.001, "A storm refills a hole up to the limit, %.3f m" % _ground(Vector2(0, 3)))
			_check(absf(_ground(Vector2(-17, -1)) - HIGH_M) < 0.001, "Snowfall reaches a limit above the painted snow")
			_check(_ground(Vector2(0, 20)) == 2.0, "Snow outside grows to the top")

## Start a storm for this test, or stop it with 0.
func _blow(rate: float) -> void:
	SnowSurfaceManager.blizzard_active = rate > 0.0
	SnowSurfaceManager.blizzard_accumulation_rate = rate
	gpu.ambient_accumulation_enabled = rate > 0.0
	gpu.ambient_accumulation_rate = rate

## Levelling all snow, as the debug menu does, keeps the limits too.
func _check_levelled_snow() -> void:
	SnowSurfaceManager.reset_all_snow(1.0)
	for i in 4:
		gpu._process(1.0 / 60.0)
		await get_tree().process_frame
	atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
	_check_limits("levelled snow")
	_check(_ground(Vector2(0, 20)) == 2.0 and _drawn(Vector2(0, 20)) > 1.99, "Levelled snow is full elsewhere")

## A field that leaves takes its limits along.
func _check_release() -> void:
	field.queue_free()
	await get_tree().process_frame
	await get_tree().process_frame
	_check(gpu.limited_fields.is_empty() and gpu.limited_tiles.is_empty(), "A removed field leaves no limits behind")

## Compare every collision vertex, and the atlas at the same place, with the limits.
func _check_limits(title: String) -> void:
	var ground: PackedFloat32Array = field.published_heights
	var over := Vector2.ZERO
	var where := Vector2.ZERO
	for i in ground.size():
		if limits[i] >= SnowMap.MAX_HEIGHT_M:
			continue
		var at: Vector2 = Vector2(i % (field.cells.x + 1), i / (field.cells.x + 1)) * field.spacing - field.metres * 0.5
		# The pixel lies up to half a pixel beside the vertex, which matters on the slope between two limits.
		var beside := 0.0 if _is_level(i) else 0.12
		over.x = maxf(over.x, ground[i] - limits[i])
		var drawn := _drawn(at) - limits[i] - beside
		if drawn > over.y:
			over.y = drawn
			where = at
	_check(over.x < 0.0005, "Collision stays below the limits in %s, %.4f m over" % [title, over.x])
	_check(over.y < TOLERANCE_M, "The atlas stays below the limits in %s, %.4f m over at %s" % [title, over.y, where])

## True when the limits around vertex [param i] are all the same.
func _is_level(i: int) -> bool:
	var row: int = field.cells.x + 1
	for other: int in [i - 1, i + 1, i - row, i + row]:
		if other >= 0 and other < limits.size() and limits[other] != limits[i]:
			return false
	return true

## Print the GPU time of lowering all limited tiles, and the main thread's time per frame of a storm.
func _measure_storm() -> void:
	_reset()
	_blow(0.005)
	var start := Time.get_ticks_usec()
	for i in 600:
		gpu._hold_limits_in_storm(0.005 / 60.0)
		gpu._set_snowfall(gpu.snowfall_offset + 0.005 / 60.0)
	print("LIMIT main thread %.4f ms per frame, %d tiles" % [(Time.get_ticks_usec() - start) / 600000.0, gpu.limited_tiles.size()])
	_blow(0.0)
