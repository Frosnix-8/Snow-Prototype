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


## A group of neighbouring chunks that one worker edits as a single grid, so that snow can cross their borders.
## Only used by physical snow. See snow_physics.gd for the rules.
## Heights and lengths are in grid cells here, which leaves slopes unchanged.
class Cluster:
	const Physics = preload("snow_physics.gd")
	## Settling steps per batch, and how many cells they may examine in total. Unfinished work continues in the next
	## batch, so a large collapse never holds back fresh footprints.
	const STEPS := 6
	const BUDGET := 700
	## Excess height in cells below which snow stays put.
	const REST := 0.01
	## Empty cells kept around the window so that lookups never leave it.
	const PAD := 4
	const NEIGHBOURS: Array[Vector2i] = [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1),
			Vector2i(1, 1), Vector2i(-1, -1), Vector2i(1, -1), Vector2i(-1, 1)]
	const SECTORS := 16

	## Snapshots owned by this worker, by chunk coordinates.
	var chunks: Dictionary[Vector2i, Chunk] = {}
	## Ordered events in the format of [member Chunk.events], with the displaced share of each.
	var events: Array[Vector4] = []
	var shares := PackedFloat32Array()
	## Cells that may slide in this batch.
	var loose: Dictionary[Vector2i, bool] = {}
	## Cells left for the next batch, grouped by the chunks they need. Each key is an inclusive first and last chunk.
	## Sorting them here keeps the main thread from walking through every cell.
	var leftover: Dictionary[Rect2i, Dictionary] = {}
	## Samples that may be edited, across the whole field.
	var bounds: Rect2i
	var chunk_cells: int
	## Number of chunks along each side of the field.
	var grid: Vector2i
	var cells_per_metre: float
	var ceiling: float

	## Part of the field held in [member heights]. Cells of other chunks and pinned borders are NAN.
	var window: Rect2i
	## Height before any of this batch's snowfall. The real height is this plus [member fallen], up to the ceiling.
	var heights := PackedFloat32Array()
	var fallen := 0.0
	var touched: Dictionary[int, bool] = {}

	## Apply the events in order, let the snow settle, then hand the result back to the chunks.
	func run() -> void:
		_open()
		for i in events.size():
			var event := events[i]
			if event.z == 0.0:
				fallen += event.w
			elif event.w < 0.0:
				_add(event)
			else:
				_press(event, shares[i])
		_settle()
		_close()

	## Current height of a window index. NAN stays NAN, and fails every comparison.
	func _height(i: int) -> float:
		var height := heights[i] + fallen
		return ceiling if height > ceiling else height

	func _set_height(i: int, height: float) -> void:
		heights[i] = height - fallen
		touched[i] = true

	## Copy the chunks into one grid.
	func _open() -> void:
		window = Rect2i()
		for chunk: Chunk in chunks.values():
			var rect := Rect2i(chunk.origin, chunk.size)
			window = window.merge(rect) if window.has_area() else rect
		window = window.grow(PAD)
		heights.resize(window.size.x * window.size.y)
		heights.fill(NAN)
		for chunk: Chunk in chunks.values():
			var samples := chunk.collision_heights()
			var part := chunk.interior
			for z in range(part.position.y, part.end.y):
				var from := (z - chunk.origin.y) * chunk.size.x - chunk.origin.x
				var to := (z - window.position.y) * window.size.x - window.position.x
				for x in range(part.position.x, part.end.x):
					heights[to + x] = samples[from + x]
		# A sample shared with a chunk outside this cluster must not change, or the seam would open.
		for key in chunks:
			var chunk := chunks[key]
			for step in NEIGHBOURS:
				if chunks.has(key + step):
					continue
				var other := Rect2i((key + step) * chunk_cells, Vector2i.ONE * (chunk_cells + 1))
				var shared := other.intersection(Rect2i(chunk.origin, chunk.size))
				# Past the edge of the field there is no chunk to disagree with.
				if not Rect2i(Vector2i.ZERO, grid).has_point(key + step):
					continue
				for z in range(shared.position.y, shared.end.y):
					for x in range(shared.position.x, shared.end.x):
						heights[_index(Vector2i(x, z))] = NAN

	func _index(cell: Vector2i) -> int:
		return (cell.y - window.position.y) * window.size.x + cell.x - window.position.x

	func _cell(i: int) -> Vector2i:
		@warning_ignore("integer_division")
		return window.position + Vector2i(i % window.size.x, i / window.size.x)

	## Write changed samples into every chunk that holds them.
	func _close() -> void:
		for chunk: Chunk in chunks.values():
			if fallen > 0.0:
				chunk.snow(fallen)
		for i in touched:
			var cell := _cell(i)
			var height := _height(i)
			var last := cell / chunk_cells
			var first := (cell - Vector2i.ONE).max(Vector2i.ZERO) / chunk_cells
			for z in range(first.y, last.y + 1):
				for x in range(first.x, last.x + 1):
					var chunk: Chunk = chunks.get(Vector2i(x, z))
					if chunk and chunk.interior.has_point(cell):
						chunk.edits[(cell.y - chunk.origin.y) * chunk.size.x + cell.x - chunk.origin.x] = height - chunk.snowfall
						chunk.changed = true
						chunk.refillable = true
		heights.clear()
		touched.clear()

	## Editable cells within [param reach] of a point.
	func _around(center: Vector2, reach: float) -> Rect2i:
		var first := Vector2i((center - Vector2.ONE * reach).ceil())
		var end := Vector2i((center + Vector2.ONE * reach).floor()) + Vector2i.ONE
		return Rect2i(first, end - first).intersection(bounds).intersection(window.grow(-PAD))

	## Raise the snow, with the same profile as the atlas.
	func _add(event: Vector4) -> void:
		var center := Vector2(event.x, event.y)
		var area := _around(center, event.z)
		for z in range(area.position.y, area.end.y):
			for x in range(area.position.x, area.end.x):
				var cell := Vector2i(x, z)
				var distance := center.distance_to(cell)
				var i := _index(cell)
				var old := _height(i)
				if distance < event.z and old < ceiling:
					_set_height(i, minf(ceiling, old - event.w * ceiling * smoothstep(0.0, 1.0, 1.0 - distance / event.z)))
		_loosen(area)

	## Queue the cells of an area that might slide. Everything flatter than the weakest wall can hold is left out, so the
	## smooth bowl of a large crater costs nothing to settle.
	func _loosen(area: Rect2i) -> void:
		for z in range(area.position.y, area.end.y):
			for x in range(area.position.x, area.end.x):
				var cell := Vector2i(x, z)
				var i := _index(cell)
				var height := _height(i)
				for n in range(0, 8, 2):
					var step := NEIGHBOURS[n]
					var drop := absf(height - _height(i + step.y * window.size.x + step.x))
					if drop > Physics.NARROW_SLOPE * (1.0 if n < 4 else sqrt(2.0)):
						loose[cell] = true
						loose[cell + step] = true

	## Lower the snow, then pile a share of it up outside, sector by sector.
	func _press(event: Vector4, share: float) -> void:
		var center := Vector2(event.x, event.y)
		var reach := event.z
		var strength := event.w * ceiling
		# Few samples lie under a small stamp. Treat it as one sector.
		var sectors := SECTORS if reach > 3.0 else 1
		var removed := PackedFloat32Array()
		var edges := PackedFloat32Array()
		removed.resize(sectors)
		edges.resize(sectors)
		var total := 0.0
		var contact: Dictionary[int, bool] = {}
		var area := _around(center, reach + 1.0)
		for z in range(area.position.y, area.end.y):
			for x in range(area.position.x, area.end.x):
				var cell := Vector2i(x, z)
				var offset := Vector2(cell) - center
				var distance := offset.length()
				var i := _index(cell)
				var old := _height(i)
				if is_nan(old):
					continue
				if distance >= reach:
					continue
				var floor_height := maxf(0.0, ceiling - strength * smoothstep(0.0, 1.0, 1.0 - distance / reach))
				if old < floor_height - 0.001:
					continue
				contact[i] = true
				var sector := int(fposmod(offset.angle() / TAU, 1.0) * sectors) % sectors
				edges[sector] = maxf(edges[sector], distance)
				if old > floor_height:
					_set_height(i, floor_height)
					removed[sector] += old - floor_height
					total += old - floor_height
		if total <= 0.0:
			return
		if share <= 0.0:
			_loosen(area)
			return
		var piles := PackedInt32Array()
		var weights := PackedFloat32Array()
		var sum := 0.0
		area = _around(center, reach + Physics.rim_width(reach / cells_per_metre) * cells_per_metre)
		for z in range(area.position.y, area.end.y):
			for x in range(area.position.x, area.end.x):
				var offset := Vector2(x, z) - center
				var i := _index(Vector2i(x, z))
				if contact.has(i) or is_nan(heights[i]):
					continue
				# Blend the two nearest sectors, or rims would show their borders.
				var turn := fposmod(offset.angle() / TAU, 1.0) * sectors - 0.5
				var a := posmod(floori(turn), sectors)
				var b := (a + 1) % sectors
				var mix := turn - floorf(turn)
				var amount := lerpf(removed[a], removed[b], mix)
				if amount <= 0.0:
					continue
				# The true edge lies between the last sample in contact and the next one.
				var edge := minf(lerpf(edges[a], edges[b], mix) + 0.5, reach)
				var width := Physics.rim_width(edge / cells_per_metre) * cells_per_metre
				var t := (offset.length() - edge) / width
				if t <= 0.0 or t >= 1.0:
					continue
				var weight := amount * t * (1.0 - t) * (1.0 - t) / (width * (edge / 12.0 + width / 30.0)) * sectors / TAU
				piles.append(i)
				weights.append(weight)
				sum += weight
		if sum <= 0.0:
			_loosen(area)
			return
		# Correct for the coarse grid. Limit it, so that one sample cannot receive the whole rim of a footprint.
		var scale := share * minf(total / sum, 1.5)
		for n in piles.size():
			var i := piles[n]
			_set_height(i, minf(ceiling, _height(i) + weights[n] * scale))
		_loosen(area)

	## Slope that the snow at a window index can hold. See the narrow wall rules in snow_physics.gd.
	func _slope_limit(i: int) -> float:
		var height := _height(i)
		var reach := maxi(1, roundi(Physics.NARROW_REACH * cells_per_metre))
		var points := mini(Physics.NARROW_POINTS, PAD / reach)
		var ridge := 0.0
		for n in range(0, 8, 2):
			var step := NEIGHBOURS[n]
			var jump := (step.y * window.size.x + step.x) * reach
			var crest := 0
			var top := height
			for k in range(-points, points + 1):
				# NAN never compares greater, so walls and other clusters count as level ground.
				var other := _height(i + jump * k)
				if other > top:
					top = other
					crest = k
			var length := step.length() * reach
			var before := 0.0
			var after := 0.0
			for k in range(-points, points + 1):
				if k == crest:
					continue
				var slope := (top - _height(i + jump * k)) / (length * absi(k - crest))
				if k < crest and slope > before:
					before = slope
				elif k > crest and slope > after:
					after = slope
			ridge = maxf(ridge, minf(before, after))
			if ridge >= Physics.NARROW_FULL:
				break
		return lerpf(Physics.STABLE_SLOPE, Physics.NARROW_SLOPE, smoothstep(Physics.NARROW_START, Physics.NARROW_FULL, ridge))

	## Slide snow that is too steep. Only cells near a recent change are examined.
	func _settle() -> void:
		var inner := window.grow(-PAD)
		var front: Dictionary[int, bool] = {}
		var later: Dictionary[int, bool] = {}
		for cell in loose:
			if inner.has_point(cell):
				front[_index(cell)] = true
		loose.clear()
		var jumps := PackedInt32Array()
		for step in NEIGHBOURS:
			jumps.append(step.y * window.size.x + step.x)
		var budget := BUDGET
		for round in STEPS:
			var moves: Dictionary[int, float] = {}
			for i in front:
				if budget <= 0:
					later[i] = true
					continue
				budget -= 1
				var height := _height(i)
				if is_nan(height):
					continue
				var limit := -1.0
				for n in 8:
					var j := i + jumps[n]
					var other := _height(j)
					if is_nan(other):
						# The neighbouring chunk joins the next batch.
						if bounds.has_point(_cell(j)):
							later[i] = true
						continue
					var length := 1.0 if n < 4 else sqrt(2.0)
					if height - other <= Physics.NARROW_SLOPE * length:
						continue
					if limit < 0.0:
						limit = _slope_limit(i)
					var excess := height - other - limit * length
					if excess > REST:
						moves[i] = moves.get(i, 0.0) - Physics.FLOW * excess
						moves[j] = moves.get(j, 0.0) + Physics.FLOW * excess * Physics.SLIDE_KEEP
			front = {}
			for i in moves:
				_set_height(i, clampf(_height(i) + moves[i], 0.0, ceiling))
				front[i] = true
				for jump in jumps:
					front[i + jump] = true
			if front.is_empty():
				break
		later.merge(front)
		for i in later:
			var cell := _cell(i)
			if bounds.has_point(cell):
				# A sample on a chunk edge belongs to both chunks.
				var first := (cell - Vector2i.ONE * (PAD + 1)).max(Vector2i.ZERO) / chunk_cells
				var last := ((cell + Vector2i.ONE * PAD) / chunk_cells).min(grid - Vector2i.ONE)
				var span := Rect2i(first, last - first)
				if not leftover.has(span):
					leftover[span] = {}
				leftover[span][cell] = true

## Independent groups of chunks for [method run_cluster]. Their chunks are also listed in [member work].
var clusters: Array[Cluster] = []

## Evaluate one cluster. Like [method run], each index is scheduled once.
func run_cluster(index: int) -> void:
	clusters[index].run()
