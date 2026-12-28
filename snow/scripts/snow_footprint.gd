extends RefCounted
## The mark that one footprint leaves in the collision: as deep wherever it falls between the height points.
##
## A footprint is barely wider than the distance between two points, and the profile of a stamp is pointed. Read at the
## points alone, the same print came out anywhere between nothing and its full depth. This spreads the print over the
## points around it instead. Each axis has a weight that is 1 near the middle and falls to 0 within one cell, so at least
## one point always gets the whole depth, and all weights together are always the same.[br]
## The depth is such that a print takes away as much snow as the profile of the stamp does. That is what prints took on
## average before, and what they take from the visible snow. So trodden snow keeps its height, which decides how much it
## slows a player, and there is no depth to tune here. The mark is wider and flatter than the visible one.[br]
## One object holds one print. Workers make their own. All lengths are in grid cells.

## Rings into which [method _init] divides the profile to add up the snow it takes away.
const RINGS := 8

## Middle of the print in grid coordinates.
var center: Vector2
## Distance along one axis at which the weight reaches 0.
var half_width: float
## Heights that the profile presses down to in each ring, from the middle outwards.
var floors := PackedFloat32Array()
## Area of each ring, divided by the sum of all weights.
var shares := PackedFloat32Array()

## Distance along one axis from the middle to where the mark of a print with this [param reach] ends.
static func half_width_of(reach: float) -> float:
	return (maxi(1, roundi(2.0 * reach) - 1) + 1) * 0.5

## [param event] has the format of [member Chunk.events]. [param ceiling] is the greatest height of the snow, and
## [param lift] raises the floor of the stamp.
func _init(event: Vector4, ceiling: float, lift: float) -> void:
	center = Vector2(event.x, event.y)
	half_width = half_width_of(event.z)
	# Along one axis the weights sum to the width of the mark less the cell over which they fall.
	var all_weights := (2.0 * half_width - 1.0) ** 2.0
	var ring := event.z / RINGS
	for i in RINGS:
		var distance := (i + 0.5) * ring
		var pressed := event.w * ceiling * smoothstep(0.0, 1.0, 1.0 - distance / event.z)
		floors.append(maxf(0.0, maxf(0.0, ceiling - pressed) + lift))
		shares.append(TAU * distance * ring / all_weights)

## Share of the depth that the point at [param x], [param z] gets, from 0 to 1.
func weight(x: int, z: int) -> float:
	return clampf(half_width - absf(x - center.x), 0.0, 1.0) * clampf(half_width - absf(z - center.y), 0.0, 1.0)

## Height that is left of [param old] where the print has [param part] of its depth, from [method weight].
func press(old: float, part: float) -> float:
	var depth := 0.0
	for i in RINGS:
		if old <= floors[i]:
			break
		depth += (old - floors[i]) * shares[i]
	return maxf(minf(old, floors[0]), old - depth * part)
