extends RefCounted
## Applies snow edits on worker copies of individual collision chunks.
## Each worker owns one snapshot. Share starting terrain read-only and apply edits in event
## order.

const Footprint = preload("snow_footprint.gd")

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
	## Lowest starting height, which decides whether snowfall still has room. Where a maximum depth lies below the
	## ceiling, only the room left under it counts.
	var baseline: float
	var terrain := PackedFloat32Array()
	## Greatest height of each sample, for chunks with a painted maximum depth. Empty when only the ceiling counts.
	## Shared read-only by the snapshots.
	var limits := PackedFloat32Array()
	var snowfall := 0.0
	var edits: Dictionary[int, float] = {}
	var pinned := PackedInt32Array()
	## Ordered stamps for this dispatch. A zero reach denotes uniform weather.
	var events: Array[Vector4] = []
	## For each event, how far the floor of the stamp is raised, as a share of [member ceiling].
	var lifts := PackedFloat32Array()
	## For each event, 1 when it is a footprint, see snow_footprint.gd.
	var prints := PackedByteArray()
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
		lifts.clear()
		prints.clear()
		if not limits.is_empty():
			terrain.resize(limits.size())
			terrain.fill(baseline)
			keep_below_limits()

	## Lower the starting terrain to the maximum depths and find out how much room is left for snowfall.
	func keep_below_limits() -> void:
		var room := 0.0
		for i in limits.size():
			terrain[i] = minf(terrain[i], limits[i])
			room = maxf(room, limits[i] - terrain[i])
		baseline = ceiling - room
		refillable = room > 0.0

	## The worker only needs editable state. Border indices are immutable.
	func snapshot() -> Chunk:
		var copy := Chunk.new(origin, size, interior, ceiling)
		copy.baseline = baseline
		copy.terrain = terrain
		copy.limits = limits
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
		if not limits.is_empty():
			if snowfall != 0.0:
				for i in terrain.size():
					heights[i] = minf(limits[i], terrain[i] + snowfall)
		elif terrain.is_empty() or background == ceiling:
			heights.fill(background)
		elif snowfall != 0.0:
			for i in terrain.size():
				heights[i] = minf(ceiling, terrain[i] + snowfall)
		for index in pinned:
			heights[index] = 0.0
		for index in edits.keys():
			var top := ceiling if limits.is_empty() else limits[index]
			var height := minf(top, edits[index] + snowfall)
			if height == heights[index]:
				edits.erase(index)
			else:
				heights[index] = height
		refillable = background < ceiling or not edits.is_empty()
		return heights

	## XY is the global sample center, Z the reach, W the signed normalized depth.
	## Negative depth refills. Both copies of an edge use identical global coordinates.
	## [param lift] raises the floor of a stamp that presses, as a share of the ceiling.
	func stamp(event: Vector4, lift: float) -> void:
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
				var top := ceiling if limits.is_empty() else limits[i]
				var old := minf(top, stored + snowfall)
				var height := minf(top, old + amount) if refill else minf(old, maxf(0.0, maxf(0.0, ceiling - amount) + lift * ceiling))
				if height != old:
					edits[i] = height - snowfall
					changed = true
					refillable = true

	## Lower the snow under a footprint. [param event] and [param lift] are those of [method stamp].
	func press_print(event: Vector4, lift: float) -> void:
		var footprint := Footprint.new(event, ceiling, lift * ceiling)
		var first := interior.position.max(Vector2i((footprint.center - Vector2.ONE * footprint.half_width).ceil()))
		var end := interior.end.min(Vector2i((footprint.center + Vector2.ONE * footprint.half_width).floor()) + Vector2i.ONE)
		for z in range(first.y, end.y):
			var row := (z - origin.y) * size.x - origin.x
			for x in range(first.x, end.x):
				var i := row + x
				var stored: float = edits.get(i, baseline if terrain.is_empty() else terrain[i])
				var old := minf(ceiling if limits.is_empty() else limits[i], stored + snowfall)
				var height := footprint.press(old, footprint.weight(x, z))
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
	for i in chunk.events.size():
		var event := chunk.events[i]
		if event.z == 0.0:
			chunk.snow(event.w)
		elif chunk.prints[i]:
			chunk.press_print(event, chunk.lifts[i])
		else:
			chunk.stamp(event, chunk.lifts[i])
	chunk.events.clear()
	chunk.lifts.clear()
	chunk.prints.clear()


## A group of neighbouring chunks that one worker edits as a single grid, so that snow can cross their borders.
## Only used by physical snow. See snow_physics.gd for the rules.
## A large landing covers more than ten thousand cells, so the loops over areas read [member heights] directly. Calls
## of [method _height] and dictionaries would double their time.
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
	## Ordered events in the format of [member Chunk.events], with the displaced share and the lift of each, 1 for those
	## whose snow must not slide yet, and 1 for footprints.
	var events: Array[Vector4] = []
	var shares := PackedFloat32Array()
	var lifts := PackedFloat32Array()
	var waits := PackedByteArray()
	var prints := PackedByteArray()
	## Cells that may slide in this batch.
	var loose: Dictionary[Vector2i, bool] = {}
	## Cells left for the next batch, grouped by the chunks they need. Each key is an inclusive first and last chunk.
	## Sorting them here keeps the main thread from walking through every cell.
	var leftover: Dictionary[Rect2i, Dictionary] = {}
	## Cells beside a path that is still being dug, grouped like [member leftover]. They slide in a later batch.
	var waiting: Dictionary[Rect2i, Dictionary] = {}
	## Samples that may be edited, across the whole field.
	var bounds: Rect2i
	var chunk_cells: int
	## Number of chunks along each side of the field.
	var grid: Vector2i
	var cells_per_metre: float
	var ceiling: float
	## Values of the snow when this batch started. A swap on the main thread replaces them and never changes these.
	var values: SnowPhysicsValues

	## Part of the field held in [member heights]. Cells of other chunks and pinned borders are NAN.
	var window: Rect2i
	## Height before any of this batch's snowfall. The real height is this plus [member fallen], up to [member limits].
	var heights := PackedFloat32Array()
	var fallen := 0.0
	## Greatest height of each cell of the window: the ceiling, or less where a map painted a maximum depth.
	var limits := PackedFloat32Array()
	## Which cells changed, as one byte per cell of the window, and the rectangle around them.
	var touched := PackedByteArray()
	var touched_area: Rect2i
	## Heights along one line through a cell. Kept to save an allocation per cell.
	var line := PackedFloat32Array()

	## Apply the events in order, let the snow settle, then hand the result back to the chunks.
	func run() -> void:
		_open()
		var ready := loose
		var path: Dictionary[Vector2i, bool] = {}
		for i in events.size():
			var event := events[i]
			loose = path if waits[i] else ready
			if event.z == 0.0:
				fallen += event.w
			elif event.w < 0.0:
				_add(event)
			else:
				_press(event, shares[i], lifts[i] * ceiling, prints[i] == 1)
		loose = ready
		_settle()
		for cell in path:
			_keep_cell(cell, waiting)
		_close()

	## Current height of a window index. NAN stays NAN, and fails every comparison.
	func _height(i: int) -> float:
		var height := heights[i] + fallen
		return limits[i] if height > limits[i] else height

	func _set_height(i: int, height: float) -> void:
		heights[i] = height - fallen
		touched[i] = 1

	## Copy the chunks into one grid.
	func _open() -> void:
		window = Rect2i()
		for chunk: Chunk in chunks.values():
			var rect := Rect2i(chunk.origin, chunk.size)
			window = window.merge(rect) if window.has_area() else rect
		window = window.grow(PAD)
		heights.resize(window.size.x * window.size.y)
		heights.fill(NAN)
		limits.resize(heights.size())
		limits.fill(ceiling)
		touched.resize(heights.size())
		for chunk: Chunk in chunks.values():
			var samples := chunk.collision_heights()
			var part := chunk.interior
			for z in range(part.position.y, part.end.y):
				var from := (z - chunk.origin.y) * chunk.size.x - chunk.origin.x
				var to := (z - window.position.y) * window.size.x - window.position.x
				for x in range(part.position.x, part.end.x):
					heights[to + x] = samples[from + x]
			if not chunk.limits.is_empty():
				_open_limits(chunk)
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

	## Copy the maximum depths of [param chunk] into the grid.
	func _open_limits(chunk: Chunk) -> void:
		for z in chunk.size.y:
			var to := _index(chunk.origin + Vector2i(0, z))
			for x in chunk.size.x:
				limits[to + x] = chunk.limits[z * chunk.size.x + x]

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
		for chunk: Chunk in chunks.values():
			var part := chunk.interior.intersection(touched_area)
			for z in range(part.position.y, part.end.y):
				var from := (z - window.position.y) * window.size.x - window.position.x
				var to := (z - chunk.origin.y) * chunk.size.x - chunk.origin.x
				for x in range(part.position.x, part.end.x):
					if touched[from + x]:
						chunk.edits[to + x] = minf(heights[from + x] + fallen, limits[from + x]) - chunk.snowfall
						chunk.changed = true
						chunk.refillable = true
		heights.clear()
		limits.clear()
		touched.clear()

	## Remember that cells of [param area] may have changed.
	func _touch(area: Rect2i) -> void:
		touched_area = touched_area.merge(area) if touched_area.has_area() else area

	## Editable cells within [param reach] of a point.
	func _around(center: Vector2, reach: float) -> Rect2i:
		var first := Vector2i((center - Vector2.ONE * reach).ceil())
		var end := Vector2i((center + Vector2.ONE * reach).floor()) + Vector2i.ONE
		return Rect2i(first, end - first).intersection(bounds).intersection(window.grow(-PAD))

	## Raise the snow, with the same profile as the atlas.
	func _add(event: Vector4) -> void:
		var center := Vector2(event.x, event.y)
		var area := _around(center, event.z)
		_touch(area)
		for z in range(area.position.y, area.end.y):
			for x in range(area.position.x, area.end.x):
				var cell := Vector2i(x, z)
				var distance := center.distance_to(cell)
				var i := _index(cell)
				var old := _height(i)
				if distance < event.z and old < limits[i]:
					_set_height(i, minf(limits[i], old - event.w * ceiling * smoothstep(0.0, 1.0, 1.0 - distance / event.z)))
		_loosen(area)

	## Queue the cells of an area that might slide. Everything flatter than the weakest wall can hold is left out, so the
	## smooth bowl of a large crater costs nothing to settle.
	func _loosen(area: Rect2i) -> void:
		var width := window.size.x
		var straight := values.narrow_slope
		var diagonal := straight * sqrt(2.0)
		for z in range(area.position.y, area.end.y):
			var row := (z - window.position.y) * width - window.position.x
			for x in range(area.position.x, area.end.x):
				var i := row + x
				var height := heights[i]
				# The ceiling only makes drops smaller, so most cells need no closer look. NAN fails every comparison.
				if (absf(height - heights[i + 1]) > straight or absf(height - heights[i + width]) > straight
						or absf(height - heights[i + width + 1]) > diagonal or absf(height - heights[i - width + 1]) > diagonal):
					_loosen_cell(Vector2i(x, z), i)

	## Queue the pairs of a cell and its neighbours that are steep enough to slide.
	func _loosen_cell(cell: Vector2i, i: int) -> void:
		var height := _height(i)
		for n in range(0, 8, 2):
			var step := NEIGHBOURS[n]
			var drop := absf(height - _height(i + step.y * window.size.x + step.x))
			if drop > values.narrow_slope * (1.0 if n < 4 else sqrt(2.0)):
				loose[cell] = true
				loose[cell + step] = true

	## Lower the snow, then pile a share of it up outside, sector by sector. [param lift] raises the floor of the stamp,
	## in cells. A footprint lowers the snow as described in snow_footprint.gd.
	func _press(event: Vector4, share: float, lift: float, is_print: bool) -> void:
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
		var contact := PackedByteArray()
		contact.resize(heights.size())
		var footprint: Footprint = null
		if is_print:
			footprint = Footprint.new(event, ceiling, lift)
			# Always the same edge, so that the rim does not depend on the place either.
			edges[0] = reach
		var area := _around(center, reach + 1.0)
		for z in range(area.position.y, area.end.y):
			var row := (z - window.position.y) * window.size.x - window.position.x
			var dz := z - center.y
			for x in range(area.position.x, area.end.x):
				var i := row + x
				if is_print:
					var part := footprint.weight(x, z)
					if part <= 0.0 or is_nan(heights[i]):
						continue
					contact[i] = 1
					var before := minf(heights[i] + fallen, limits[i])
					var after := footprint.press(before, part)
					if after < before:
						heights[i] = after - fallen
						touched[i] = 1
						removed[0] += before - after
						total += before - after
					continue
				var dx := x - center.x
				var distance := sqrt(dx * dx + dz * dz)
				if distance >= reach or is_nan(heights[i]):
					continue
				var old := minf(heights[i] + fallen, limits[i])
				var floor_height := maxf(0.0, maxf(0.0, ceiling - strength * smoothstep(0.0, 1.0, 1.0 - distance / reach)) + lift)
				if old < floor_height - 0.001:
					continue
				contact[i] = 1
				var sector := 0 if sectors == 1 else int(fposmod(atan2(dz, dx) / TAU, 1.0) * sectors) % sectors
				if distance > edges[sector]:
					edges[sector] = distance
				if old > floor_height:
					heights[i] = floor_height - fallen
					touched[i] = 1
					removed[sector] += old - floor_height
					total += old - floor_height
		if total <= 0.0:
			return
		_touch(area)
		if share <= 0.0:
			_loosen(area)
			return
		var piles := PackedInt32Array()
		var weights := PackedFloat32Array()
		var sum := 0.0
		var outside := reach + values.rim_width_around(reach / cells_per_metre) * cells_per_metre
		area = _around(center, outside)
		_touch(area)
		for z in range(area.position.y, area.end.y):
			var row := (z - window.position.y) * window.size.x - window.position.x
			for x in range(area.position.x, area.end.x):
				var i := row + x
				if contact[i] or is_nan(heights[i]):
					continue
				var offset := Vector2(x, z) - center
				if offset.length() >= outside:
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
				var width := values.rim_width_around(edge / cells_per_metre) * cells_per_metre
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
			_set_height(i, minf(limits[i], _height(i) + weights[n] * scale))
		_loosen(area)

	## Slope that the snow at a window index can hold. See the narrow wall rules in snow_physics.gd.
	func _slope_limit(i: int) -> float:
		var height := _height(i)
		var reach := maxi(1, roundi(Physics.NARROW_REACH * cells_per_metre))
		var points := mini(Physics.NARROW_POINTS, PAD / reach)
		line.resize(points * 2 + 1)
		var ridge := 0.0
		for n in range(0, 8, 2):
			var step := NEIGHBOURS[n]
			var jump := (step.y * window.size.x + step.x) * reach
			var crest := 0
			var top := height
			for k in range(-points, points + 1):
				# NAN never compares greater, so walls and other clusters count as level ground.
				var j := i + jump * k
				var other := heights[j] + fallen
				if other > limits[j]:
					other = limits[j]
				line[k + points] = other
				if other > top:
					top = other
					crest = k
			var length := step.length() * reach
			var before := 0.0
			var after := 0.0
			for k in range(-points, points + 1):
				if k == crest:
					continue
				var slope := (top - line[k + points]) / (length * absi(k - crest))
				if k < crest and slope > before:
					before = slope
				elif k > crest and slope > after:
					after = slope
			ridge = maxf(ridge, minf(before, after))
			if ridge >= values.narrow_full:
				break
		return lerpf(values.stable_slope, values.narrow_slope, smoothstep(values.narrow_start, values.narrow_full, ridge))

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
		var narrow_slope := values.narrow_slope
		var flow := values.flow
		var slide_keep := values.slide_keep
		var budget := BUDGET
		var lowest := window.end
		var highest := window.position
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
					var other := heights[j] + fallen
					if is_nan(other):
						# The neighbouring chunk joins the next batch.
						if bounds.has_point(_cell(j)):
							later[i] = true
						continue
					var length := 1.0 if n < 4 else sqrt(2.0)
					# Snow over the limit is not there. It can only make this neighbour higher than the cell.
					if height - other <= narrow_slope * length:
						continue
					if limit < 0.0:
						limit = _slope_limit(i)
					var excess := height - other - limit * length
					if excess > REST:
						moves[i] = moves.get(i, 0.0) - flow * excess
						moves[j] = moves.get(j, 0.0) + flow * excess * slide_keep
			front = {}
			for i in moves:
				var moved := _cell(i)
				lowest = lowest.min(moved)
				highest = highest.max(moved)
				_set_height(i, clampf(_height(i) + moves[i], 0.0, limits[i]))
				front[i] = true
				for jump in jumps:
					front[i + jump] = true
			if front.is_empty():
				break
		if lowest <= highest:
			_touch(Rect2i(lowest, highest - lowest + Vector2i.ONE))
		later.merge(front)
		for i in later:
			var cell := _cell(i)
			if bounds.has_point(cell):
				_keep_cell(cell, leftover)

	## Keep a cell for a later batch, under the chunks that it needs.
	func _keep_cell(cell: Vector2i, into: Dictionary[Rect2i, Dictionary]) -> void:
		# A sample on a chunk edge belongs to both chunks.
		var first := (cell - Vector2i.ONE * (PAD + 1)).max(Vector2i.ZERO) / chunk_cells
		var last := ((cell + Vector2i.ONE * PAD) / chunk_cells).min(grid - Vector2i.ONE)
		var span := Rect2i(first, last - first)
		if not into.has(span):
			into[span] = {}
		into[span][cell] = true

## Independent groups of chunks for [method run_cluster]. Their chunks are also listed in [member work].
var clusters: Array[Cluster] = []

## Evaluate one cluster. Like [method run], each index is scheduled once.
func run_cluster(index: int) -> void:
	clusters[index].run()
