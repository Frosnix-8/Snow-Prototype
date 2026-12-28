@tool
@abstract
extends "unified_snow_weather.gd"
## Unified snow, layer 3 of 6. The collision that players walk on.
##
## The field is cut into square chunks, each with its own height shape. An edit goes through three steps:[br]
## 1. [b]Queue.[/b] [method queue_collision_stamp] and snowfall append to [member queued_edits] in order.[br]
## 2. [b]Evaluate.[/b] [method _start_chunk_workers] copies the touched chunks and applies the edits on workers.[br]
## 3. [b]Publish.[/b] [method _publish_background_shapes] uploads a few finished chunks per tick, nearest actors first.[br]
## Only the main thread touches physics shapes.

## Independent height storage and worker implementation.
const Batch = preload("snow_chunk_batch.gd")
## Spreads the work at the start of a match over all cores.
const Rows = preload("snow_rows.gd")
const BACKGROUND_INTERVAL := 8

## Maximum number of intervals along a collision chunk edge.
@export_range(4, 512) var chunk_cells := 48

## Collision resources indexed by integer chunk coordinates.
var shapes: Dictionary[Vector2i, HeightMapShape3D] = {}
## Stable chunk coordinates map to persistent sample buffers.
var chunks: Dictionary[Vector2i, Batch.Chunk] = {}
## Collision samples that rounded corners lower or remove, for the chunks that have any. Empty without rounded corners.
var outlines: Dictionary[Vector2i, ChunkOutline] = {}
## Greatest snow height of each collision vertex in grid cells, row by row, from the maximum depths painted in
## [member starting_snow]. Empty when the whole field may fill up to [constant SNOW_MAX_HEIGHT].
var depth_limits := PackedFloat32Array()
## The painted snow that [member depth_limits] came from.
var _limits_from: SnowMap
## Rise of the ground under every sample, for each chunk of a sloped field, in the units of the physics shape. The workers
## never see it: snow is edited as if the ground were level. Empty on level ground.
var rises: Dictionary[Vector2i, PackedFloat32Array] = {}
## Edits waiting for a worker batch, in order. A stamp is [code]{stamp: Vector4, bounds: Rect2i}[/code] in grid
## cells and snowfall is [code]{snowfall: float}[/code].
var queued_edits: Array[Dictionary] = []
## Displace and settle snow instead of only pressing it. Set by the snow/physical_snow project setting.
var physical := Physics.is_enabled()
## Cells that may still slide. They keep batches coming until the snow rests. The keys are the chunks that a group
## of cells needs, as an inclusive first and last chunk. See [member Batch.Cluster.leftover].
var loose_cells: Dictionary[Rect2i, Dictionary] = {}
## Like [member loose_cells], for the walls of a path that is still being dug. They join them once it pauses.
var waiting_cells: Dictionary[Rect2i, Dictionary] = {}
## Seconds since the last piece of a path was queued.
var path_pause := 0.0
## Chunks currently being evaluated.
var batch: Batch
## WorkerThreadPool handle, or -1 when no group is running.
var group_id := -1
## Only the submitted prefix belongs to the running worker batch.
var submitted := 0
## Latest worker results waiting for their turn on the main thread.
var pending_shapes: Dictionary[Vector2i, bool] = {}
## Hints are short-lived. Only pending_shapes owns the publication backlog.
var scoop_hints: Dictionary[Vector2i, bool] = {}
## Publication turn at which each chunk was last uploaded.
var last_upload: Dictionary[Vector2i, int] = {}
## Counts publication turns.
var upload_turn := 0
## Physics ticks since the field appeared.
var ticks := 0
## Published heights in metres, one per collision vertex. Built on demand, for tests and tools. Gameplay reads the
## collision shapes instead.
var published_heights: PackedFloat32Array:
	get:
		if _published_cache.is_empty():
			_published_cache = _read_published_heights()
		return _published_cache
var _published_cache: PackedFloat32Array

## The part of a rounded outline that crosses one chunk. Only the uploaded shape follows it. Edits and snowfall also
## reach the snow in a cut corner, where nobody can see or touch it.
class ChunkOutline:
	## Samples that keep only a part of their height, and that part.
	var indices := PackedInt32Array()
	var shares := PackedFloat32Array()
	## Samples without any snow around them.
	var holes := PackedInt32Array()

	## Copy [param heights] with the outline applied.
	func apply(heights: PackedFloat32Array) -> PackedFloat32Array:
		var result := heights.duplicate()
		for i in indices.size():
			result[indices[i]] *= shares[i]
		for index in holes:
			result[index] = NAN
		return result

## Drop unfinished work before the chunks disappear.
func _exit_tree() -> void:
	if Engine.is_editor_hint():
		return
	_finish_chunk_workers(false)
	SnowComputeManager.release_limits(pixels)
	super._exit_tree()

## Advance collision by one physics tick. Evaluating and publishing take turns, except when every tick evaluates.
func _update_collision(delta: float) -> void:
	ticks += 1
	if group_id >= 0 and WorkerThreadPool.is_group_task_completed(group_id):
		_finish_chunk_workers()
	_collect_snowfall(delta)
	path_pause += delta
	if ticks % maxi(1, collision_update_ratio) == 0 and group_id < 0:
		_start_chunk_workers()
		if collision_update_ratio <= 1:
			_publish_background_shapes()
	else:
		_publish_background_shapes()

#region Setup and reset

## Reuse the body for raycasts while giving each chunk an independently writable shape.
func _build_shapes() -> void:
	var bounds := Rect2i(Vector2i.ZERO, cells + Vector2i.ONE)
	if snap_border:
		bounds = bounds.grow(-1)
	for z in range(0, cells.y, chunk_cells):
		for x in range(0, cells.x, chunk_cells):
			var origin := Vector2i(x, z)
			var size := (cells - origin).min(Vector2i.ONE * chunk_cells)
			var shape := HeightMapShape3D.new()
			# Jolt falls back to a triangle mesh for rectangular or tiny maps.
			# Anchor the first sample and pad only toward positive X/Z.
			var side_cells := maxi(3, maxi(size.x, size.y))
			shape.map_width = side_cells + 1
			shape.map_depth = side_cells + 1
			var node := CollisionShape3D.new()
			node.shape = shape
			node.scale = Vector3.ONE * spacing
			var center := (Vector2(origin) + Vector2.ONE * side_cells * 0.5) * spacing - metres * 0.5
			node.position = Vector3(center.x, 0, center.y)
			add_child(node)
			shapes[origin / chunk_cells] = shape
			chunks[origin / chunk_cells] = Batch.Chunk.new(origin, size + Vector2i.ONE, bounds, SNOW_MAX_HEIGHT / spacing)
	if corner_radius > 0.0:
		_find_outlines()
	if is_sloped():
		_find_rises()

## Work out once how far the ground under each sample lies above the origin of the field.
func _find_rises() -> void:
	for key in chunks:
		var chunk := chunks[key]
		var rise := PackedFloat32Array()
		for z in chunk.size.y:
			for x in chunk.size.x:
				var place := Vector2(chunk.origin + Vector2i(x, z)) * spacing - metres * 0.5
				rise.append(ground_rise(place.x, place.y) / spacing)
		rises[key] = rise

## The samples of a chunk moved up onto its sloped ground. Holes stay holes.
func _lay_on_slope(samples: PackedFloat32Array, rise: PackedFloat32Array) -> PackedFloat32Array:
	var result := samples.duplicate()
	for i in result.size():
		result[i] += rise[i]
	return result

## Note for each chunk which samples lie on the sloping edge or outside of the rounded corners.
func _find_outlines() -> void:
	var radius := Outline.usable_radius(metres, corner_radius)
	var crossed := chunks.keys().filter(func(key: Vector2i) -> bool: return not _is_inside_outline(chunks[key], radius))
	var found: Array[ChunkOutline] = []
	found.resize(crossed.size())
	Rows.each(crossed.size(), func(i: int) -> void: found[i] = _trace_outline(chunks[crossed[i]], radius))
	for i in crossed.size():
		if not found[i].indices.is_empty() or not found[i].holes.is_empty():
			outlines[crossed[i]] = found[i]

## The samples of [param chunk] that the outline lowers or removes.
func _trace_outline(chunk: Batch.Chunk, radius: float) -> ChunkOutline:
	# Every cell that the outline crosses needs all its corners, and none lies farther out than a cell is wide.
	var cell_diagonal := spacing * sqrt(2.0)
	var field_metres := metres
	var step := spacing
	var origin := chunk.origin
	var size := chunk.size
	var indices := PackedInt32Array()
	var shares := PackedFloat32Array()
	var holes := PackedInt32Array()
	for z in size.y:
		for x in size.x:
			var place := Vector2(origin + Vector2i(x, z)) * step - field_metres * 0.5
			var inside := Outline.distance(place, field_metres, radius)
			if inside < -cell_diagonal:
				holes.append(z * size.x + x)
			elif inside < Outline.EDGE_M:
				indices.append(z * size.x + x)
				shares.append(maxf(inside, 0.0) / Outline.EDGE_M)
	var outline := ChunkOutline.new()
	outline.indices = indices
	outline.shares = shares
	outline.holes = holes
	return outline

## Whether the outline leaves every sample of [param chunk] alone. The field has no hollow corners, so no sample in
## between lies closer to the outline than the nearest corner of the chunk. A millimetre covers rounding.
func _is_inside_outline(chunk: Batch.Chunk, radius: float) -> bool:
	for corner: Vector2i in [Vector2i.ZERO, Vector2i(1, 0), Vector2i(0, 1), Vector2i.ONE]:
		var place := Vector2(chunk.origin + corner * (chunk.size - Vector2i.ONE)) * spacing - metres * 0.5
		if Outline.distance(place, metres, radius) < Outline.EDGE_M + 0.001:
			return false
	return true

# ============ MAIN: maximum depth ============

## Take the maximum depths over from [param map], or drop them when it is null or has none. The atlas and the collision
## get the same values, and both then keep every kind of snow below them: painted snow, drifts, snowfall, refills, rims
## and slides. Takes effect with the next reset.
func _use_depth_limits(map: SnowMap) -> void:
	if map == _limits_from:
		return
	_limits_from = map
	depth_limits = PackedFloat32Array()
	SnowComputeManager.release_limits(pixels)
	if map != null and map.has_limits():
		var limits := map.read_limits()
		SnowComputeManager.limit_region(pixels, SnowMap.to_compression(limits), map.limit_size)
		depth_limits = SnowMap.resample(limits, map.limit_size, cells + Vector2i.ONE)
		for i in depth_limits.size():
			depth_limits[i] /= spacing
	for key in chunks:
		chunks[key].limits = _limits_of_chunk(chunks[key])

## The part of [member depth_limits] over [param chunk], or nothing when the snow may reach the ceiling all over it.
func _limits_of_chunk(chunk: Batch.Chunk) -> PackedFloat32Array:
	var result := PackedFloat32Array()
	if depth_limits.is_empty():
		return result
	var is_limited := false
	for z in chunk.size.y:
		var first := (chunk.origin.y + z) * (cells.x + 1) + chunk.origin.x
		var row := depth_limits.slice(first, first + chunk.size.x)
		result.append_array(row)
		for limit in row:
			is_limited = is_limited or limit < chunk.ceiling
	return result if is_limited else PackedFloat32Array()

## A reset is a barrier. Discard old results before replacing all buffers.
func reset_collision_heights(value: float) -> void:
	_reset_surface(value, PackedFloat32Array())

# ============ MAIN: start a match ============

## Start from the painted snow with the drifts of this match over it, or else from drifts on level snow. One set of samples
## drives both the collision and the atlas. [param compression] is the level of snow that nobody painted.
func initialize_drifts(noise: FastNoiseLite, compression: float, amplitude: float, atlas: Image,
		pitch: float = 5.0, strength: float = 0.0, wavelength: float = 2.8, waves: float = 0.0) -> void:
	var map := _open_painted_snow()
	_use_depth_limits(map)
	if map == null:
		var samples := _sample_drifts(noise, compression, amplitude, pitch, strength, wavelength, waves)
		_reset_surface(compression, samples)
		_draw_drifts(atlas, samples)
		return
	amplitude *= clampf(map.weathering, 0.0, 1.0)
	var drifts := PackedFloat32Array()
	if amplitude > 0.0:
		drifts = _sample_drifts(noise, 0.0, amplitude, pitch, strength, wavelength, waves)
	_start_from_map(map, drifts, amplitude, compression, atlas)

## The usable file of [member starting_snow], or null without one. Reports once why a file cannot be used. The field then
## starts like one that nobody painted.
func _open_painted_snow() -> SnowMap:
	if starting_snow.is_empty():
		return null
	var map := SnowMap.open(starting_snow)
	var problem := "the file is missing or damaged" if map == null else map.find_problem(metres)
	if problem.is_empty():
		return map
	push_warning("The painted snow of %s cannot be used: %s. It starts with normal snow. (%s)" % [name, problem, starting_snow])
	return null

## Shape the collision and the atlas after [param map] with [param drifts] of the given [param amplitude] over it. The
## drifts have one sample per collision vertex, and the atlas also keeps the finer detail of the map.
func _start_from_map(map: SnowMap, drifts: PackedFloat32Array, amplitude: float, compression: float, atlas: Image) -> void:
	var grid := cells + Vector2i.ONE
	var heights := map.read_heights()
	_reset_surface(compression, Drifts.lay_over(
			SnowMap.to_compression(SnowMap.resample(heights, map.size, grid)), drifts, amplitude))
	var fine_drifts := SnowMap.resample(drifts, grid, map.size) if amplitude > 0.0 else drifts
	_draw_drifts(atlas, Drifts.lay_over(SnowMap.to_compression(heights), fine_drifts, amplitude), map.size)

## Join prior work before replacing chunk baselines and initial samples.
func _reset_surface(value: float, samples: PackedFloat32Array) -> void:
	_finish_chunk_workers(false)
	_published_cache = PackedFloat32Array()
	queued_edits.clear()
	loose_cells.clear()
	waiting_cells.clear()
	last_upload.clear()
	upload_turn = 0
	pending_shapes.clear()
	scoop_hints.clear()
	pending_snowfall = 0.0
	var keys := chunks.keys()
	var uploads: Array[PackedFloat32Array] = []
	uploads.resize(keys.size())
	# Each job changes only its own chunk. The physics shapes belong to the main thread.
	Rows.each(keys.size(), func(i: int) -> void:
		_reset_chunk(chunks[keys[i]], value, samples)
		uploads[i] = _shape_heights(keys[i]))
	for i in keys.size():
		shapes[keys[i]].map_data = uploads[i]

## Give [param chunk] its starting heights: its part of [param samples], or level snow at [param value] without any.
func _reset_chunk(chunk: Batch.Chunk, value: float, samples: PackedFloat32Array) -> void:
	chunk.reset(value)
	if samples.is_empty():
		return
	var size := chunk.size
	var ceiling := chunk.ceiling
	var terrain := PackedFloat32Array()
	terrain.resize(size.x * size.y)
	# Track the lowest starting height for the snowfall saturation test.
	var lowest := ceiling
	for z in size.y:
		var row := (chunk.origin.y + z) * (cells.x + 1) + chunk.origin.x
		for x in size.x:
			var height := ceiling * (1.0 - samples[row + x])
			terrain[z * size.x + x] = height
			lowest = minf(lowest, height)
	chunk.terrain = terrain
	chunk.baseline = lowest
	chunk.refillable = lowest < ceiling
	if not chunk.limits.is_empty():
		chunk.keep_below_limits()

#endregion

#region 1. Queue edits

## Queue one circular edit in 0–1 field coordinates, matching the profile of the atlas stamp.
## [param displaced] is the share of the removed snow that piles up around the stamp, for physical snow.
## [param lift] raises the floor of the stamp, as a share of the full height.
## [param waits] keeps the snow around the stamp from sliding until the path that it belongs to is dug.
## [param footprint] makes the stamp as deep wherever it falls between the height points, see snow_footprint.gd.
## Returns the touched sample bounds. A negative size means nothing was queued.
func queue_collision_stamp(local_uv: Vector2, diameter: float, depth: float, add := false, displaced := 0.0, lift := 0.0,
		waits := false, footprint := false) -> Rect2i:
	var empty := Rect2i(0, 0, -1, -1)
	if allocation_failed or no_collision or diameter <= 0 or depth <= 0:
		return empty
	# Snow that fell before this stamp must not refill the print it leaves.
	_queue_snowfall()
	var center := local_uv * Vector2(cells)
	var reach := diameter * 0.5 / spacing
	var half_width := Batch.Footprint.half_width_of(reach) if footprint else reach
	var first := Vector2i((center - Vector2.ONE * half_width).ceil()).max(Vector2i.ZERO)
	var last := Vector2i((center + Vector2.ONE * half_width).floor()).min(cells)
	if first.x > last.x or first.y > last.y:
		return empty
	var bounds := Rect2i(first, last - first)
	# The sign of the last component tells the worker whether to add or compress.
	var stamp := Vector4(center.x, center.y, reach, -depth if add else depth)
	queued_edits.append({&"stamp": stamp, &"bounds": bounds, &"displaced": displaced, &"lift": lift, &"waits": waits,
			&"footprint": footprint})
	if waits:
		path_pause = 0.0
	return bounds

## Queue the snowfall collected so far, keeping it in order with the stamps around it.
func _queue_snowfall() -> void:
	var fallen := _take_snowfall()
	if fallen > 0.0:
		queued_edits.append({&"snowfall": fallen / spacing})

## True while an edit still waits for a worker batch or is being evaluated.
func has_pending_edits() -> bool:
	return not queued_edits.is_empty()

#endregion

#region 2. Evaluate on workers

## Route each ordered edit to each overlapping chunk, including shared edges.
func _start_chunk_workers() -> void:
	_queue_snowfall()
	if not physical:
		loose_cells.clear()
		waiting_cells.clear()
	_release_path()
	if queued_edits.is_empty() and loose_cells.is_empty():
		return
	batch = Batch.new()
	submitted = queued_edits.size()
	if physical:
		_start_cluster_workers()
		return
	var inputs: Dictionary[Vector2i, Batch.Chunk] = {}
	# Fold snowfall only until a chunk receives its first stamp. From then
	# on, the worker must see every refill in order between stamps.
	var snowfall := 0.0
	for i in submitted:
		var edit := queued_edits[i]
		var operation := _edit_to_stamp(edit)
		if operation.z == 0.0:
			snowfall += operation.w
			for active_chunk in batch.work:
				active_chunk.events.append(operation)
				active_chunk.lifts.append(0.0)
				active_chunk.prints.append(0)
			continue
		var bounds: Rect2i = edit.bounds
		var first := _first_chunk(bounds)
		var last := _last_chunk(bounds)
		for z in range(first.y, last.y + 1):
			for x in range(first.x, last.x + 1):
				var key := Vector2i(x, z)
				if not inputs.has(key):
					var copy := chunks[key].snapshot()
					if snowfall > 0.0:
						copy.snow(snowfall)
					inputs[key] = copy
					batch.work.append(copy)
				inputs[key].events.append(operation)
				inputs[key].lifts.append(edit.lift)
				inputs[key].prints.append(int(edit.footprint))
	if snowfall > 0.0:
		for key in chunks:
			if not inputs.has(key) and chunks[key].refillable:
				chunks[key].snow(snowfall)
				pending_shapes[key] = true
	var count := batch.work.size()
	if use_thread and count > 1:
		group_id = WorkerThreadPool.add_group_task(batch.run, count, mini(4, count), false, "Snow chunks")
	else:
		for i in count:
			batch.run(i)
		_finish_chunk_workers()

## Let the walls of a path slide once the digging has paused. All of them start in the same batch.
func _release_path() -> void:
	if waiting_cells.is_empty() or path_pause < Physics.PATH_PAUSE_S:
		return
	_merge_cells(waiting_cells, loose_cells)
	waiting_cells = {}

## Add cells, grouped by the chunks that they need, to others.
func _merge_cells(cells_by_span: Dictionary[Rect2i, Dictionary], into: Dictionary[Rect2i, Dictionary]) -> void:
	for span in cells_by_span:
		if into.has(span):
			into[span].merge(cells_by_span[span])
		else:
			into[span] = cells_by_span[span]

## Physical snow crosses chunk borders. Chunks reached by the same stamp or slide form a cluster, and each cluster
## goes to one worker.
func _start_cluster_workers() -> void:
	# Group the chunks first. Each entry of areas is the chunk rectangle of a stamp or a loose cell.
	var parents: Dictionary[Vector2i, Vector2i] = {}
	var stamp_chunks: Dictionary[int, Vector2i] = {}
	var field := Rect2i(Vector2i.ZERO, cells + Vector2i.ONE)
	for i in submitted:
		var edit := queued_edits[i]
		if edit.has(&"snowfall"):
			continue
		var stamp: Vector4 = edit.stamp
		var reach := stamp.z + Physics.current.rim_width_around(stamp.z * spacing) / spacing + Batch.Cluster.PAD
		var first := Vector2i((Vector2(stamp.x, stamp.y) - Vector2.ONE * reach).floor())
		var last := Vector2i((Vector2(stamp.x, stamp.y) + Vector2.ONE * reach).ceil())
		var area := Rect2i(first, last - first).intersection(field)
		first = _first_chunk(area)
		stamp_chunks[i] = _link_chunks(Rect2i(first, _last_chunk(area) - first), parents)
	for span in loose_cells:
		_link_chunks(span, parents)
	var clusters: Dictionary[Vector2i, Batch.Cluster] = {}
	for key in parents:
		var root := _find_root(key, parents)
		if not clusters.has(root):
			var fresh := Batch.Cluster.new()
			fresh.bounds = field.grow(-1) if snap_border else field
			fresh.chunk_cells = chunk_cells
			fresh.grid = (cells + Vector2i.ONE * (chunk_cells - 1)) / chunk_cells
			fresh.cells_per_metre = 1.0 / spacing
			fresh.ceiling = SNOW_MAX_HEIGHT / spacing
			fresh.values = Physics.current
			clusters[root] = fresh
			batch.clusters.append(fresh)
		var copy := chunks[key].snapshot()
		clusters[root].chunks[key] = copy
		batch.work.append(copy)
	for span in loose_cells:
		clusters[_find_root(span.position, parents)].loose.merge(loose_cells[span])
	loose_cells = {}
	# Every cluster sees all the snowfall, in order with its own stamps.
	var snowfall := 0.0
	for i in submitted:
		var operation := _edit_to_stamp(queued_edits[i])
		if operation.z == 0.0:
			snowfall += operation.w
			for cluster in batch.clusters:
				cluster.events.append(operation)
				cluster.shares.append(0.0)
				cluster.lifts.append(0.0)
				cluster.waits.append(0)
				cluster.prints.append(0)
		else:
			var cluster := clusters[_find_root(stamp_chunks[i], parents)]
			cluster.events.append(operation)
			cluster.shares.append(queued_edits[i].displaced)
			cluster.lifts.append(queued_edits[i].lift)
			cluster.waits.append(int(queued_edits[i].waits))
			cluster.prints.append(int(queued_edits[i].footprint))
	if snowfall > 0.0:
		for key in chunks:
			if not parents.has(key) and chunks[key].refillable:
				chunks[key].snow(snowfall)
				pending_shapes[key] = true
	var count := batch.clusters.size()
	if use_thread and count > 0:
		group_id = WorkerThreadPool.add_group_task(batch.run_cluster, count, mini(4, count), false, "Physical snow")
	else:
		for i in count:
			batch.run_cluster(i)
		_finish_chunk_workers()

## Put all chunks of [param span], an inclusive first and last chunk, in one group and return one of them.
func _link_chunks(span: Rect2i, parents: Dictionary[Vector2i, Vector2i]) -> Vector2i:
	var first := span.position
	var last := span.end
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var key := Vector2i(x, z)
			if not parents.has(key):
				parents[key] = key
			parents[_find_root(key, parents)] = _find_root(first, parents)
	return first

## Representative chunk of a group.
func _find_root(key: Vector2i, parents: Dictionary[Vector2i, Vector2i]) -> Vector2i:
	while parents[key] != key:
		key = parents[key]
	return key

## Pack an edit for the workers. Snowfall has no diameter, which is how they tell it apart.
func _edit_to_stamp(edit: Dictionary) -> Vector4:
	if edit.has(&"snowfall"):
		return Vector4(0, 0, 0, edit.snowfall)
	return edit.stamp

## Include the preceding chunk at shared starting edges.
func _first_chunk(bounds: Rect2i) -> Vector2i:
	return (bounds.position - Vector2i.ONE).max(Vector2i.ZERO) / chunk_cells

## Clamp the ending chunk to field cells.
func _last_chunk(bounds: Rect2i) -> Vector2i:
	return bounds.end.min(cells - Vector2i.ONE) / chunk_cells

## Join before accessing buffers. Only the main thread modifies physics resources.
func _finish_chunk_workers(publish: bool = true) -> void:
	if not batch:
		return
	if group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(group_id)
		group_id = -1
	if publish:
		_published_cache = PackedFloat32Array()
		for chunk in batch.work:
			var key := chunk.origin / chunk_cells
			chunks[key] = chunk
			if chunk.changed:
				pending_shapes[key] = true
		for cluster in batch.clusters:
			_merge_cells(cluster.leftover, loose_cells)
			_merge_cells(cluster.waiting, waiting_cells)
	queued_edits = queued_edits.slice(submitted)
	submitted = 0
	batch = null

#endregion

#region 3. Publish to physics

## A ray is a scheduling hint only. Never wait for workers or replay edits here.
func prioritize_scoop(world_point: Vector3) -> void:
	_mark_nearby(world_point, spacing, scoop_hints)

## Evaluate and upload everything now, waiting for workers. Meant for tests and tools.
func publish_collision_now() -> void:
	_finish_chunk_workers()
	_start_chunk_workers()
	_finish_chunk_workers()
	for key in pending_shapes.keys():
		_publish_shape(key)
	scoop_hints.clear()

## Gather a bounded neighbourhood per actor instead of ranking the whole field.
## The server resolves all snowball hits. Clients predict only their own throws.
func _publish_background_shapes() -> void:
	if pending_shapes.is_empty():
		scoop_hints.clear()
		return
	upload_turn += 1
	var server := multiplayer.has_multiplayer_peer() and multiplayer.is_server() and not multiplayer.multiplayer_peer is OfflineMultiplayerPeer
	var nearby := scoop_hints
	for actor in get_tree().get_nodes_in_group(&"snow_collision_focus"):
		if not actor is Node3D or not actor.is_inside_tree():
			continue
		if not actor.is_multiplayer_authority() and not server:
			continue
		var point: Vector3 = actor.global_position
		_mark_nearby(point, 0.75, nearby)
		if actor is RigidBody3D:
			_mark_nearby(point + actor.linear_velocity * 0.1, 0.75, nearby)
		elif actor is CharacterBody3D:
			_mark_nearby(point + actor.velocity * 0.1, 0.75, nearby)

	# Dictionary insertion order makes the oldest outstanding key the next
	# background upload. Coalescing an edit never moves it to the back.
	var budget := 2 if server and nearby.size() > 1 else 1
	for slot in budget:
		if pending_shapes.is_empty():
			break
		var best := Vector2i(-1, -1)
		var oldest := upload_turn + 1
		if slot != 0 or upload_turn % BACKGROUND_INTERVAL != 0:
			for key in nearby:
				if pending_shapes.has(key):
					var previous: int = last_upload.get(key, -1)
					if previous < oldest:
						best = key
						oldest = previous
		if best.x < 0:
			# Spend at most one spare slot on distant terrain.
			if slot > 0:
				break
			best = pending_shapes.find_key(true)
		_publish_shape(best)
		last_upload[best] = upload_turn
	scoop_hints.clear()

## Include both sides of seams without clamping off-field actors onto edge chunks.
func _mark_nearby(world_point: Vector3, radius: float, keys: Dictionary[Vector2i, bool]) -> void:
	var local := to_local(world_point)
	var point := Vector2(local.x, local.z) + metres * 0.5
	var extent := Vector2.ONE * radius
	var side := spacing * chunk_cells
	var first := Vector2i(((point - extent) / side).floor())
	var last := Vector2i(((point + extent) / side).floor())
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var key := Vector2i(x, z)
			if chunks.has(key):
				keys[key] = true

## Upload a shape and update publication tracking.
func _publish_shape(key: Vector2i) -> void:
	_upload_heights(key)
	pending_shapes.erase(key)
	_published_cache = PackedFloat32Array()

## Hand the heights of a chunk to its physics shape.
func _upload_heights(key: Vector2i) -> void:
	shapes[key].map_data = _shape_heights(key)

## The heights of a chunk as its physics shape needs them. NaN samples are holes. Keep worker data and gameplay bounds
## unpadded.
func _shape_heights(key: Vector2i) -> PackedFloat32Array:
	var side := shapes[key].map_width
	var chunk := chunks[key]
	var samples := chunk.collision_heights()
	if outlines.has(key):
		samples = outlines[key].apply(samples)
	if rises.has(key):
		samples = _lay_on_slope(samples, rises[key])
	var width := chunk.size.x
	if width < side:
		var padded := PackedFloat32Array()
		var holes := PackedFloat32Array()
		holes.resize(side - width)
		holes.fill(NAN)
		for row in chunk.size.y:
			padded.append_array(samples.slice(row * width, (row + 1) * width))
			padded.append_array(holes)
		samples = padded
	if chunk.size.y < side:
		var tail := PackedFloat32Array()
		tail.resize(side * (side - chunk.size.y))
		tail.fill(NAN)
		samples.append_array(tail)
	return samples

## Assemble the heights of every chunk above its ground into one grid. Holes count as height 0.
func _read_published_heights() -> PackedFloat32Array:
	var result := PackedFloat32Array()
	var pitch := cells.x + 1
	result.resize(pitch * (cells.y + 1))
	for key in chunks:
		var chunk := chunks[key]
		var published := shapes[key].map_data
		var stride := shapes[key].map_width
		var rise: PackedFloat32Array = rises.get(key, PackedFloat32Array())
		var width := chunk.size.x
		for z in chunk.size.y:
			var row: int = (chunk.origin.y + z) * pitch + chunk.origin.x
			for x in width:
				var height := published[z * stride + x]
				if not rise.is_empty():
					height -= rise[z * width + x]
				result[row + x] = 0.0 if is_nan(height) else height * spacing
	return result

#endregion
