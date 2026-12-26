extends RefCounted
## Outline of a snow field with rounded corners.
##
## The shader include [code]shaders/snow_outline.gdshaderinc[/code] holds the same math for drawing. Change both together,
## or players walk on snow that is not drawn. All places are measured from the middle of the field, in metres.

## Width of the edge that slopes down to the base of a field with rounded corners, in metres.
const EDGE_M := 0.5
## Straight pieces in the arc of one corner of [method polygon].
const ARC_STEPS := 12

## The largest radius up to [param radius] that a field of [param metres] has room for.
static func usable_radius(metres: Vector2, radius: float) -> float:
	return clampf(radius, 0.0, minf(metres.x, metres.y) * 0.5)

## Metres from [param place] to the outline. Positive inside.
static func distance(place: Vector2, metres: Vector2, radius: float) -> float:
	var beyond := place.abs() - metres * 0.5 + Vector2.ONE * radius
	return radius - beyond.max(Vector2.ZERO).length() - minf(maxf(beyond.x, beyond.y), 0.0)

## Share of its height that the snow keeps at [param place]: 1 inside and 0 on the outline and beyond it.
static func share(place: Vector2, metres: Vector2, radius: float) -> float:
	return clampf(distance(place, metres, radius) / EDGE_M, 0.0, 1.0)

## The outline as a closed polygon. Without a radius it has the four corners of the field.
static func polygon(metres: Vector2, radius: float) -> PackedVector2Array:
	var points := PackedVector2Array()
	var steps := ARC_STEPS if radius > 0.0 else 0
	for corner in 4:
		var side: Vector2 = [Vector2(1, 1), Vector2(-1, 1), Vector2(-1, -1), Vector2(1, -1)][corner]
		var center := side * (metres * 0.5 - Vector2.ONE * radius)
		for step in steps + 1:
			var angle := (corner + step / float(maxi(steps, 1))) * PI * 0.5
			points.append(center + (Vector2.from_angle(angle) * radius if radius > 0.0 else Vector2.ZERO))
	return points
