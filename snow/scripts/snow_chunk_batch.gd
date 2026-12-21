extends RefCounted
## Applies snow edits on worker copies of individual collision chunks.
## Each worker owns one snapshot. Share starting terrain read-only and apply edits in event
## order.

## A frozen list of independent height chunks. No scene objects enter the pool.

## One physics shape's samples in local units, including repeated edge vertices.
## Owns a rectangular set of collision samples. The worker edits a snapshot until the batch
## joins.
class Chunk:
	## Global grid position and sample count including the last row/column.
	var origin: Vector2i
	var size: Vector2i
	## Editable sample rectangle, excluding pinned outer vertices.
	var interior: Rect2i
	## Heights are stored relative to snowfall at the time of the last edit.
	## Optional immutable starting heights are shared by worker snapshots.
	var ceiling: float
	var baseline: float
	var terrain := PackedFloat32Array()
	var snowfall := 0.0
	var edits: Dictionary[int, float] = {}
	var pinned := PackedInt32Array()
	## Ordered stamps for this dispatch. A zero reach denotes uniform weather.
	var events: Array[Vector4] = []
	## True when weather may change the chunk or an upload is required, respectively.
	var refillable := false
	var changed := false

	## Define the writable portion using global sample coordinates.
	func _init(first: Vector2i, dimensions: Vector2i, bounds: Rect2i, maximum: float) -> void:
		origin = first
		size = dimensions
		interior = Rect2i(origin, size).intersection(bounds)
		ceiling = maximum

	## Convert compression to baseline and clear drift terrain and accumulated state.
	func reset(compression: float) -> void:
		terrain = PackedFloat32Array()
		baseline = ceiling * (1.0 - compression)
		snowfall = 0.0
		edits.clear()
		pinned.clear()
		if interior.size != size:
			for z in size.y:
				for x in size.x:
					if not interior.has_point(origin + Vector2i(x, z)):
						pinned.append(z * size.x + x)
		refillable = compression > 0.0
		events.clear()

	## The worker only needs editable state. Border indices are immutable.
	func snapshot() -> Chunk:
		var copy := Chunk.new(origin, size, interior, ceiling)
		copy.baseline = baseline
		copy.terrain = terrain
		copy.snowfall = snowfall
		copy.refillable = refillable
		copy.edits = edits.duplicate()
		copy.pinned = pinned
		return copy

	## Advance weather in event order without walking any samples.
	func snow(amount: float) -> void:
		if not refillable:
			return
		snowfall += amount
		changed = true
		refillable = baseline + snowfall < ceiling or not edits.is_empty()

	## Only physics publication needs a dense array. Retire edits once they
	## reach the same height as the surrounding snow.
	func collision_heights() -> PackedFloat32Array:
		var heights := PackedFloat32Array()
		var background := minf(ceiling, baseline + snowfall)
		if not terrain.is_empty() and snowfall == 0.0:
			heights = terrain.duplicate()
		else:
			heights.resize(size.x * size.y)
		if terrain.is_empty() or background == ceiling:
			heights.fill(background)
		elif snowfall != 0.0:
			for i in terrain.size():
				heights[i] = minf(ceiling, terrain[i] + snowfall)
		for index in pinned:
			heights[index] = 0.0
		for index in edits.keys():
			var height := minf(ceiling, edits[index] + snowfall)
			if height == heights[index]:
				edits.erase(index)
			else:
				heights[index] = height
		refillable = background < ceiling or not edits.is_empty()
		return heights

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
				var stored: float = edits.get(i, baseline if terrain.is_empty() else terrain[i])
				var old := minf(ceiling, stored + snowfall)
				var height := minf(ceiling, old + amount) if refill else minf(old, maxf(0.0, ceiling - amount))
				if height != old:
					edits[i] = height - snowfall
					changed = true
					refillable = true

## Each index is scheduled exactly once and owns its chunk until the group joins.
var work: Array[Chunk] = []

## Execute the ordered stream without reading any mutable state from the body.
func run(index: int) -> void:
	var chunk := work[index]
	# A fresh snapshot may already carry leading snowfall from dispatch.
	for event in chunk.events:
		if event.z == 0.0:
			chunk.snow(event.w)
		else:
			chunk.stamp(event)
	chunk.events.clear()
