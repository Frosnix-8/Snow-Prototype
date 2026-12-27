@tool
class_name SnowMap
extends Resource
## The painted snow a field starts a match with.
##
## The weather of each match lies over it: the random wind drifts of that match raise and lower the painted snow, as much as
## [member weathering] allows. The painted snow is the average that they leave.[br]
## Paint it in SnowRoller, the arena builder of Snowballing, or build one from code with [method write_heights].[br]
## Heights are metres above the base of the field, from 0 (bare ground) to [constant MAX_HEIGHT_M].
## They sit on the corners of a regular grid, row by row, so the first and last ones lie exactly on the border.[br]
## The file holds a lossless picture of the heights in steps of half a millimetre, finer than the snow atlas can show.
## Every peer has its own copy of the file, so nothing has to be sent when a match starts. The host only sends
## [method fingerprint], which lets a guest with other files notice it before the map loads.

## Spreads long loops over all cores.
const Rows = preload("snow_rows.gd")
## Height of full snow in metres. [constant SnowSurface.SNOW_MAX_HEIGHT] is the same number.
const MAX_HEIGHT_M := 2.0
## Heights between bare ground and full snow. One step is 0.49 mm.
const STEPS := 4096
## Maximum depths per metre. They change slowly from spot to spot, so a coarse grid is enough.
const LIMIT_DENSITY := 2
## Heights per metre of a new map. Twice the density of the collision, so each collision vertex reads one height.
const DEFAULT_DENSITY := 8

## What the file name of a map scene gains to name its painted snow, as in [code]quarry_snow.res[/code].
const FILE_SUFFIX := "_snow"

## Size in metres of the field this was painted for. Another size would stretch the snow.
@export_storage var metres := Vector2.ZERO
## Number of heights along X and Z.
@export_storage var size := Vector2i.ZERO
## The heights as a lossless picture. Use [method read_heights] instead of reading this.
@export_storage var picture := PackedByteArray()
## Strength of the wind drifts that each match lays over this snow, from 0 for exactly the painted snow to 1 for drifts as
## tall as on fields without painted snow.
@export_storage var weathering := 1.0
## The greatest depth that the snow may ever have in each spot, as a lossless picture like [member picture]. Empty when
## the whole field may fill up to [constant MAX_HEIGHT_M]. Use [method read_limits] instead of reading this.
@export_storage var limit_picture := PackedByteArray()
## Number of maximum depths along X and Z. They cover the same area as the heights, with far fewer values.
@export_storage var limit_size := Vector2i.ZERO
## Any text that stands for the rest of the map, such as its walls. It becomes part of [method fingerprint], so peers also
## notice a map that differs in something other than snow. The snow itself never uses it.
@export_storage var version := ""

## Grid that a field of [param metres] needs with [param density] heights per metre.
static func grid_for(metres: Vector2, density := DEFAULT_DENSITY) -> Vector2i:
	return Vector2i((metres * density).round()).max(Vector2i.ONE) + Vector2i.ONE

## The painted snow in [param path], or null when the file is missing or holds something else.
static func open(path: String) -> SnowMap:
	return load(path) as SnowMap if ResourceLoader.exists(path) else null

## Path of the painted snow that belongs to a map scene. A map with several fields gives each one its own [param field].
static func path_for(scene: String, field := "") -> String:
	return scene.get_basename() + FILE_SUFFIX + ("" if field.is_empty() else "_" + field.to_snake_case()) + ".res"

## A short text that changes when any painted snow file beside [param scene] does. Empty without painted snow.
static func fingerprint(scene: String) -> String:
	var prefix := path_for(scene).get_basename().get_file()
	var folder := scene.get_base_dir()
	var sums := PackedStringArray()
	for file in ResourceLoader.list_directory(folder):
		if file.begins_with(prefix) and file.get_extension() == "res":
			sums.append(file + FileAccess.get_md5(folder.path_join(file)))
	sums.sort()
	return "" if sums.is_empty() else "".join(sums).md5_text()

## What keeps this map from being used on a field of [param field_metres], in plain words. Empty when it fits.
func find_problem(field_metres: Vector2) -> String:
	if not metres.is_equal_approx(field_metres):
		return "it was painted for %s x %s m, but the field is %s x %s m" % [metres.x, metres.y, field_metres.x, field_metres.y]
	if read_heights().is_empty():
		return "the picture inside the file is damaged"
	if has_limits() and read_limits().is_empty():
		return "its maximum depths are damaged"
	return ""

## Unpack the heights in metres, or nothing when the file is damaged.
func read_heights() -> PackedFloat32Array:
	return _unpack(picture, size)

## Pack heights in metres. [param grid] is the number of heights along X and Z, over a field of [param field_metres].
func write_heights(heights: PackedFloat32Array, grid: Vector2i, field_metres: Vector2) -> void:
	picture = _pack(heights, grid)
	size = grid
	metres = field_metres
	emit_changed()

## True when this map limits the depth of the snow somewhere.
func has_limits() -> bool:
	return not limit_picture.is_empty()

## Unpack the maximum depths in metres. Empty without limits, or when they are damaged.
func read_limits() -> PackedFloat32Array:
	return _unpack(limit_picture, limit_size)

## Pack maximum depths in metres, over the same field as the heights. [constant MAX_HEIGHT_M] means no limit. An array
## without a single limit removes them all, and the field then costs and plays as if there had never been any.
func write_limits(limits: PackedFloat32Array, grid: Vector2i) -> void:
	var is_limited := Array(limits).any(func(limit: float) -> bool: return limit < MAX_HEIGHT_M)
	limit_picture = _pack(limits, grid) if is_limited else PackedByteArray()
	limit_size = grid if is_limited else Vector2i.ZERO
	emit_changed()

## Unpack the [param grid] of metres in a lossless picture, or nothing when [param file] is damaged.
static func _unpack(file: PackedByteArray, grid: Vector2i) -> PackedFloat32Array:
	var heights := PackedFloat32Array()
	var image := Image.new()
	# Check the signature first. Godot reports its own errors for anything that is not a PNG.
	if file.size() < 8 or file.slice(1, 4).get_string_from_ascii() != "PNG" \
			or image.load_png_from_buffer(file) != OK or image.get_size() != grid \
			or image.get_format() != Image.FORMAT_LA8:
		return heights
	var steps := image.get_data()
	const STEP_M := MAX_HEIGHT_M / STEPS
	return Rows.gather(grid.x * grid.y, 1, func(first: int, end: int) -> PackedFloat32Array:
		var part := PackedFloat32Array()
		part.resize(end - first)
		for i in part.size():
			part[i] = minf(steps.decode_u16((first + i) * 2) * STEP_M, MAX_HEIGHT_M)
		return part)

## Pack a [param grid] of metres into a lossless picture.
static func _pack(heights: PackedFloat32Array, grid: Vector2i) -> PackedByteArray:
	assert(heights.size() == grid.x * grid.y)
	var steps := PackedByteArray()
	steps.resize(heights.size() * 2)
	const STEPS_PER_M := STEPS / MAX_HEIGHT_M
	for i in heights.size():
		steps.encode_u16(i * 2, clampi(roundi(heights[i] * STEPS_PER_M), 0, STEPS))
	# The low and the high byte become grey and alpha, which PNG predicts like one 16-bit value.
	return Image.create_from_data(grid.x, grid.y, false, Image.FORMAT_LA8, steps).save_png_to_buffer()

## Heights of [param grid] on another grid over the same field, blended between the nearest four.
static func resample(heights: PackedFloat32Array, grid: Vector2i, wanted: Vector2i) -> PackedFloat32Array:
	if grid == wanted:
		return heights
	var ratio := Vector2(grid - Vector2i.ONE) / Vector2((wanted - Vector2i.ONE).max(Vector2i.ONE))
	var width := wanted.x
	return Rows.gather(wanted.y, width, func(first: int, end: int) -> PackedFloat32Array:
		var result := PackedFloat32Array()
		result.resize((end - first) * width)
		for z in range(first, end):
			var row := minf(z * ratio.y, grid.y - 1)
			var top := int(row) * grid.x
			var bottom := mini(int(row) + 1, grid.y - 1) * grid.x
			var down := row - int(row)
			for x in width:
				var column := minf(x * ratio.x, grid.x - 1)
				var left := int(column)
				var right := mini(left + 1, grid.x - 1)
				var across := column - left
				result[(z - first) * width + x] = lerpf(lerpf(heights[top + left], heights[top + right], across),
						lerpf(heights[bottom + left], heights[bottom + right], across), down)
		return result)

## The heights as compression, from 0 (full snow) to 1 (bare ground).
static func to_compression(heights: PackedFloat32Array) -> PackedFloat32Array:
	return Rows.gather(heights.size(), 1, func(first: int, end: int) -> PackedFloat32Array:
		var result := heights.slice(first, end)
		for i in result.size():
			result[i] = 1.0 - result[i] / MAX_HEIGHT_M
		return result)
