extends RefCounted
## A frozen list of independent height chunks. No scene objects enter the pool.

## One physics shape's samples in local units, including repeated edge vertices.
class Chunk:
	## Global grid position and sample count including the last row/column.
	var origin: Vector2i
	var size: Vector2i
	## Editable sample rectangle, excluding pinned outer vertices.
	var interior: Rect2i
	## Height ceiling in shape-local units and persistent row-major data.
	var ceiling: float
	var data := PackedFloat32Array()
	## Ordered stamps for this dispatch. A zero reach denotes uniform weather.
	var events: Array[Vector4] = []
	## True when weather may change the chunk or an upload is required, respectively.
	var refillable := false
	var changed := false
	## All samples share one height until a stamp changes one of them.
	var uniform_height := false

	## Define the writable portion using global sample coordinates.
	func _init(first: Vector2i, dimensions: Vector2i, bounds: Rect2i, maximum: float) -> void:
		origin = first
		size = dimensions
		interior = Rect2i(origin, size).intersection(bounds)
		ceiling = maximum
		data.resize(size.x * size.y)

	## Initialize all samples and pin only the outer boundary of a snippet.
	func reset(compression: float) -> void:
		data.fill(ceiling * (1.0 - compression))
		if interior.size != size:
			for z in size.y:
				for x in size.x:
					if not interior.has_point(origin + Vector2i(x, z)):
						data[z * size.x + x] = 0.0
		refillable = compression > 0.0
		uniform_height = interior.size == size
		events.clear()

	## Integrate snowfall and retire this chunk when its last depression fills.
	func snow(amount: float) -> void:
		if not refillable:
			return
		if uniform_height:
			var height := minf(ceiling, data[0] + amount)
			data.fill(height)
			refillable = height < ceiling
			changed = true
			return
		refillable = false
		for z in range(interior.position.y, interior.end.y):
			var row := (z - origin.y) * size.x - origin.x
			for i in range(row + interior.position.x, row + interior.end.x):
				var height := minf(ceiling, data[i] + amount)
				data[i] = height
				if height < ceiling:
					refillable = true
		changed = true
		uniform_height = not refillable and interior.size == size

	## XY is the global sample center, Z the reach, W the signed normalized depth.
	## Negative depth refills. Both copies of an edge use identical global coordinates.
	func stamp(event: Vector4) -> void:
		var refill := event.w < 0.0
		if refill and not refillable:
			return
		var center := Vector2(event.x, event.y)
		var reach := event.z
		var strength := absf(event.w) * ceiling
		var first := interior.position.max(Vector2i((center - Vector2.ONE * reach).ceil()))
		var end := interior.end.min(Vector2i((center + Vector2.ONE * reach).floor()) + Vector2i.ONE)
		for z in range(first.y, end.y):
			var row := (z - origin.y) * size.x - origin.x
			for x in range(first.x, end.x):
				var distance := center.distance_to(Vector2(x, z))
				if distance >= reach:
					continue
				var i := row + x
				var amount := strength * smoothstep(0.0, 1.0, 1.0 - distance / reach)
				var old := data[i]
				var height := minf(ceiling, old + amount) if refill else minf(old, maxf(0.0, ceiling - amount))
				if height != old:
					data[i] = height
					changed = true
					refillable = true
					uniform_height = false

## Each index is scheduled exactly once and owns its chunk until the group joins.
var work: Array[Chunk] = []

## Execute the ordered stream without reading any mutable state from the body.
func run(index: int) -> void:
	var chunk := work[index]
	chunk.changed = false
	for event in chunk.events:
		if event.z == 0.0:
			chunk.snow(event.w)
		else:
			chunk.stamp(event)
	chunk.events.clear()
