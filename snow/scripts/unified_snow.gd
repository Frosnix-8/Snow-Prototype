@tool
extends Snow_Tile
## One axis-aligned snow body. Mesh LOD and collision partitions are independent.

## Local X/Z dimensions in metres, snapped to whole collision cells.
@export var metres := Vector2(96, 96):
	set(value):
		metres = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
			_update_editor_mesh()
			_print_editor_texture_resolution()
## Height of the flat lightmap surface above the ground origin, used in the editor.
@export_range(0.0, SNOW_MAX_HEIGHT, 0.01, "suffix:m") var lightmap_height := 1.0:
	set(value):
		lightmap_height = clampf(value, 0.0, SNOW_MAX_HEIGHT)
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_mesh()
## Adds ambient fill to the gameplay snow when this field has a baked lightmap.
@export_range(0.0, 1.0, 0.01) var baked_ambient_fill := 0.0
## Requested texels per square metre. 1600 gives 40 samples per metre on each axis.
## Zero retains the legacy pixels reservation.
@export_range(0, 1000, 0.0001, "or_greater", "suffix:texels/m²") var texels_per_square_metre := 0.0:
	set(value):
		texels_per_square_metre = value
		if Engine.is_editor_hint() and is_node_ready():
			_print_editor_texture_resolution()
## Compatibility alias for older saved scenes and scripts using linear density.
var texels_per_metre: float:
	get:
		return sqrt(texels_per_square_metre)
	set(value):
		texels_per_square_metre = value * value
## Preserve this request on overflow. Multiple bodies may be protected.
@export var protect_density := false
## Resolved rectangle. Legacy scenes with zero density can still specify a fixed reservation.
@export_storage var pixels := Rect2i()
## Force the outer row of vertices and collision samples to the base plane.
@export var snap_border := false
## Source shader parameters are copied once, including custom art settings.
@export var source_material: ShaderMaterial = preload("../snow meshes/snow-shader-material.tres"):
	set(value):
		source_material = value
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_material()
## Maximum quadtree splits. Zero gives a single rectangular snippet.
@export_range(0, 7) var levels := 4
## Blend toward parent triangles with camera distance before the tree swaps meshes.
@export var geomorph := true
## Number of intervals along each edge of a leaf.
@export_range(8, 128, 8) var segments := 64
## Reserve render nodes per depth during loading. Zero grows the pool on demand.
@export_range(0, 64) var prewarm_per_level := 36
## Uniform spacing of collision samples in metres.
@export var spacing := 0.25:
	set(value):
		spacing = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
## Maximum number of intervals along a collision chunk edge.
@export_range(4, 512) var chunk_cells := 48

## Dimensions in intervals. The shared grid includes one extra row and column.
var cells: Vector2i
## Atlas origin and span in normalized UV coordinates.
var region: Rect2
## Live source material shared by all leaves with the same appearance.
var material: ShaderMaterial
## Pooled render nodes in allocation order.
var patches: Array[MeshInstance3D] = []
## One reusable plane per subdivision depth.
var planes: Array[PlaneMesh] = []
## Normalized leaf rectangles in traversal order, used to find coarser neighbours.
var leaves: Array[Rect2] = []
## Number of visible leaves in this traversal.
var visible_count := 0
## Last camera location used to rebuild the tree, in body coordinates.
var focus := Vector3.INF
## Collision resources indexed by integer chunk coordinates.
var shapes: Dictionary[Vector2i, HeightMapShape3D] = {}
## Startup planner shared by the entering surfaces.
const Layout = preload("snow_atlas_layout.gd")
## Group populated before the first child becomes ready, including nested siblings.
const LAYOUT_GROUP := &"_unified_snow_atlas"
## Lock reservations once assigned so later spawns cannot move live snow.
var layout_planned := false
## Actual texels per square metre after fitting and integer rounding.
var effective_density := 0.0
## Failed reservations never submit stamps to another body's pixels.
var allocation_failed := false

var editor_plane: PlaneMesh
var lightmap_instance: RID
var lightmap_rect: Rect2
var lightmap_slice: int

## Build the lightmap surface in geometry so the baker sees the selected height.
func _update_editor_mesh() -> void:
	var size := Vector2(maxf(metres.x, 0.001), maxf(metres.y, 0.001))
	if editor_plane == null:
		editor_plane = PlaneMesh.new()
		editor_plane.add_uv2 = true
		snow_mesh.mesh = editor_plane
		snow_mesh.gi_mode = GeometryInstance3D.GI_MODE_STATIC
		snow_mesh.set_instance_shader_parameter("patch_extent", Vector2.ONE)
		_update_editor_material()
	editor_plane.size = size
	editor_plane.center_offset.y = lightmap_height
	snow_mesh.custom_aabb = AABB(
		Vector3(-size.x * 0.5, lightmap_height, -size.y * 0.5),
		Vector3(size.x, 0, size.y)
	)
	snow_mesh.set_instance_shader_parameter("preview_compression", 1.0 - lightmap_height / SNOW_MAX_HEIGHT)
	snow_mesh.set_instance_shader_parameter("detail_repeats", size / TILE_SIZE)

func _update_editor_material() -> void:
	editor_plane.material = source_material

func _grid_size() -> Vector2:
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0:
		return metres
	return (metres / spacing).round().max(Vector2.ONE) * spacing

## Wait for both exported properties before snapping saved scenes. All siblings
## need their final dimensions before the first _ready plans the atlas.
func _enter_tree() -> void:
	metres = _grid_size()
	if not Engine.is_editor_hint():
		add_to_group(LAYOUT_GROUP)

## Preview the same atlas packing used at startup, without reserving any pixels.
func _print_editor_texture_resolution() -> void:
	if not is_inside_tree():
		return
	var scene := get_tree().edited_scene_root
	var bodies: Array[Node] = [self]
	var tile_name := String(name)
	if scene != null and (scene == self or scene.is_ancestor_of(self)):
		bodies = scene.find_children("*", "", true, false).filter(
			func(body: Node) -> bool: return body.has_method("_print_editor_texture_resolution"))
		if scene.has_method("_print_editor_texture_resolution"):
			bodies.push_front(scene)
		if scene != self:
			tile_name = String(scene.get_path_to(self))
	var side := 4096 if ProjectSettings.get_setting("snow/atlas_resolution", 2048) == 4096 else 2048
	var layout := Layout.plan(bodies, side)
	if not layout.has(self):
		print("[SNOW] %s: tile texture 0 × 0 px (no region fits in the %d × %d atlas)." %
			[tile_name, side, side])
		return
	var rect: Rect2i = layout[self]
	print("[SNOW] %s: tile texture %d × %d px in the %d × %d atlas (editor preview)." %
		[tile_name, rect.size.x, rect.size.y, side, side])

## Assign reservations together. Runtime additions use the unoccupied space.
func _plan_layout(side: int) -> void:
	var bodies := get_tree().get_nodes_in_group(LAYOUT_GROUP)
	var layout := Layout.plan(bodies, side)
	for body in bodies:
		if body.layout_planned:
			continue
		body.layout_planned = true
		if not layout.has(body):
			body.allocation_failed = true
			body.remove_from_group(LAYOUT_GROUP)
			push_error("Cannot fit snow surface %s in %d atlas. Check protected densities and fixed rectangles." % [body.get_path(), side])
			continue
		body.pixels = layout[body]
		body.effective_density = float(body.pixels.get_area()) / (body.metres.x * body.metres.y)
		if body.effective_density + 0.00001 < body.texels_per_square_metre:
			push_warning("Snow %s reduced from %s to %s texels/m²" % [body.get_path(), body.texels_per_square_metre, body.effective_density])

## Validate the reservation before allocating physics or render resources.
func _ready() -> void:
	if Engine.is_editor_hint():
		set_physics_process(false)
		_update_editor_mesh()
		_print_editor_texture_resolution.call_deferred()
		return
	if pending_position.y > -9999:
		global_position = pending_position
	snow_mesh.hide()
	coliision.disabled = true
	set_physics_process(false)
	var side := SnowComputeManager.atlas_resolution
	if not layout_planned:
		_plan_layout(side)
	if allocation_failed:
		return
	for other in SnowSurfaceManager.Tiles:
		if other.get_script() != get_script() or pixels.intersects(other.pixels):
			push_error("Snow rectangle overlaps another surface")
			return
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0 or not (metres / spacing).is_equal_approx((metres / spacing).round()):
		push_error("Snow dimensions must be positive multiples of spacing")
		return
	cells = Vector2i((metres / spacing).round())
	region = Rect2(Vector2(pixels.position) / side, Vector2(pixels.size) / side)
	prepare_UV_local()
	material = source_material
	prepare_material_UV()
	_find_baked_lightmap()
	for level in levels + 1:
		var plane := PlaneMesh.new()
		plane.size = metres / (1 << level)
		plane.subdivide_width = segments - 1
		plane.subdivide_depth = segments - 1
		if lightmap_instance.is_valid():
			plane.uv2_padding = 0.0
			plane.add_uv2 = true
		planes.append(plane)
		pools.append([])
		for i in mini(prewarm_per_level, 1 << (2 * level)):
			pools[level].append(_make_patch(level))
	if not no_collision:
		_build_shapes()
		TMP_CPU_heightmap_reset(0.0)
	SnowSurfaceManager.register_tile(self)
	set_physics_process(true)
	_update_tree()

## Find the saved assignment for the editor mesh in the enclosing bake scopes.
func _find_baked_lightmap() -> void:
	var scope: Node = self
	while scope != null:
		for child in scope.get_children():
			var gi := child as LightmapGI
			if gi == null or gi.light_data == null:
				continue
			# Godot serializes each user as path, atlas rectangle, slice and sub-instance.
			var users: Array = gi.light_data.get("user_data")
			var mesh_path := gi.get_path_to(snow_mesh)
			for index in range(0, users.size(), 4):
				if users[index] != mesh_path or users[index + 3] != -1:
					continue
				var baked_plane := PlaneMesh.new()
				baked_plane.size = metres
				baked_plane.add_uv2 = true
				# PlaneMesh's first corner has UV (1, 1). Its UV2 includes bake padding.
				var uv2: PackedVector2Array = baked_plane.get_mesh_arrays()[Mesh.ARRAY_TEX_UV2]
				lightmap_instance = gi.get_instance()
				lightmap_rect = Rect2(users[index + 1])
				lightmap_rect.size *= uv2[0]
				lightmap_slice = users[index + 2]
				return
		scope = scope.get_parent()

## Chunk overlap already handles all boundaries.
func _on_all_tiles_ready() -> void:
	pass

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

## Independent height storage and worker implementation.
const Batch = preload("snow_chunk_batch.gd")
## Stable chunk coordinates map to persistent sample buffers.
var chunks: Dictionary[Vector2i, Batch.Chunk] = {}
## Chunks currently being evaluated.
var batch: Batch
## WorkerThreadPool handle, or -1 when no group is running.
var group_id := -1
## Latest worker results waiting for their turn on the main thread.
var pending_shapes: Dictionary[Vector2i, bool] = {}
## Only the submitted prefix belongs to the running worker batch.
var submitted := 0
## Hints are short-lived. Only pending_shapes owns the publication backlog.
var scoop_hints: Dictionary[Vector2i, bool] = {}
var last_upload: Dictionary[Vector2i, int] = {}
var upload_turn := 0
const BACKGROUND_INTERVAL := 8

## A reset is a barrier. Discard old results before replacing all buffers.
func TMP_CPU_heightmap_reset(value: float) -> void:
	_join(false)
	snow_map_CPU = PackedFloat32Array()
	queued_events.clear()
	last_upload.clear()
	upload_turn = 0
	pending_shapes.clear()
	scoop_hints.clear()
	pending_blizzard_accumulation = 0.0
	for key in chunks:
		var chunk := chunks[key]
		chunk.reset(value)
		_upload_heights(key)
	collisions_changed = false
	CPU_important_update = false

## Collect only finished jobs during gameplay.
func _physics_process(delta: float) -> void:
	ticks += 1
	if group_id >= 0 and WorkerThreadPool.is_group_task_completed(group_id):
		_join()
	if SnowSurfaceManager.blizzard_active and not no_collision:
		pending_blizzard_accumulation += SnowSurfaceManager.blizzard_accumulation_rate * delta * SNOW_MAX_HEIGHT
	if CPU_important_update:
		CPU_collision_update()
	elif ticks % maxi(1, collision_update_ratio) == 0 and group_id < 0:
		_dispatch()
		# Separate dispatch and shape rebuilds unless every tick is a dispatch.
		if collision_update_ratio <= 1:
			_publish_background_shapes()
	else:
		_publish_background_shapes()
	if ticks % 6 == 0:
		_update_tree()

## Store weather in event order so it cannot refill a subsequent footprint early.
func _apply_weather() -> void:
	if pending_blizzard_accumulation > 0.0:
		queued_events.append({&"weather": pending_blizzard_accumulation / spacing})
		pending_blizzard_accumulation = 0.0

## Route one ordered event to each overlapping chunk, including shared edges.
func _dispatch() -> void:
	_apply_weather()
	if queued_events.is_empty():
		return
	batch = Batch.new()
	submitted = queued_events.size()
	var inputs: Dictionary[Vector2i, Batch.Chunk] = {}
	# Fold weather only until a chunk receives its first stamp. From then
	# on, the worker must see every refill in order between stamps.
	var weather := 0.0
	for i in submitted:
		var event := queued_events[i]
		var operation := _chunk_event(event)
		if operation.z == 0.0:
			weather += operation.w
			for active_chunk in batch.work:
				active_chunk.events.append(operation)
			continue
		var bounds: Rect2i = event.bounds
		var first := _first_chunk(bounds)
		var last := _last_chunk(bounds)
		for z in range(first.y, last.y + 1):
			for x in range(first.x, last.x + 1):
				var key := Vector2i(x, z)
				if not inputs.has(key):
					var copy := chunks[key].snapshot()
					if weather > 0.0:
						copy.snow(weather)
					inputs[key] = copy
					batch.work.append(copy)
				inputs[key].events.append(operation)
	if weather > 0.0:
		for key in chunks:
			if not inputs.has(key) and chunks[key].refillable:
				chunks[key].snow(weather)
				pending_shapes[key] = true
	var count := batch.work.size()
	if use_thread and count > 1:
		group_id = WorkerThreadPool.add_group_task(batch.run, count, mini(4, count), false, "Snow chunks")
	else:
		for i in count:
			batch.run(i)
		_join()

func _first_chunk(bounds: Rect2i) -> Vector2i:
	return (bounds.position - Vector2i.ONE).max(Vector2i.ZERO) / chunk_cells

func _last_chunk(bounds: Rect2i) -> Vector2i:
	return bounds.end.min(cells - Vector2i.ONE) / chunk_cells

func _chunk_event(event: Dictionary) -> Vector4:
	if event.has(&"weather"):
		return Vector4(0, 0, 0, event.weather)
	return event.stamp

## A ray is a scheduling hint only. Never wait for workers or replay edits here.
func prioritize_scoop(world_point: Vector3) -> void:
	_mark_nearby(world_point, spacing, scoop_hints)

## Join before accessing buffers. Only the main thread modifies physics resources.
func _join(publish: bool = true) -> void:
	if not batch:
		return
	if group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(group_id)
		group_id = -1
	if publish:
		snow_map_CPU = PackedFloat32Array()
		for chunk in batch.work:
			var key := chunk.origin / chunk_cells
			chunks[key] = chunk
			if chunk.changed:
				pending_shapes[key] = true
	queued_events = queued_events.slice(submitted)
	submitted = 0
	batch = null
	collisions_changed = not queued_events.is_empty()

## NaN samples are holes. Keep worker data and gameplay bounds unpadded.
func _upload_heights(key: Vector2i) -> void:
	var shape := shapes[key]
	var side := shape.map_width
	var chunk := chunks[key]
	var samples := chunk.collision_heights()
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
	shape.map_data = samples

func _publish_shape(key: Vector2i) -> void:
	_upload_heights(key)
	pending_shapes.erase(key)
	snow_map_CPU = PackedFloat32Array()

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

## Build a metre snapshot only for legacy readers. Gameplay reads collision shapes.
func _chunk_snapshot() -> PackedFloat32Array:
	var result := PackedFloat32Array()
	var pitch := cells.x + 1
	result.resize(pitch * (cells.y + 1))
	for key in chunks:
		var chunk := chunks[key]
		var published := shapes[key].map_data
		var stride := shapes[key].map_width
		var width := chunk.size.x
		for z in chunk.size.y:
			var row: int = (chunk.origin.y + z) * pitch + chunk.origin.x
			for x in width:
				result[row + x] = published[z * stride + x] * spacing
	return result

## Ensure worker references cannot outlive this layout.
func _exit_tree() -> void:
	if Engine.is_editor_hint():
		return
	_join(false)
	super._exit_tree()

## Map world X/Z to the entire body, independent of the current render tree.
func world_to_tile_uv(world_position: Vector3) -> Vector2:
	var point := to_local(world_position)
	return Vector2(point.x, point.z) / metres + Vector2.ONE * 0.5

## Convert body UV to normalized texture coordinates.
func local_to_atlas_uv(local_UV: Vector2) -> Vector2:
	return region.position + local_UV * region.size

## Preserve the public diameter convention and constrain writes to this reservation.
func GPU_snow_compression_event(local_uv: Vector2, radius: float, depth: float = 1.0, use_accumulate: bool = false) -> Error:
	if allocation_failed:
		return ERR_UNCONFIGURED
	SnowComputeManager.request_region_stamp(local_to_atlas_uv(local_uv), region.size * (0.5 * radius) / metres, depth, int(use_accumulate), pixels)
	return OK

## Footsteps follow foot height and keep their original compression limit.
func on_player_step(world_position: Vector3, collision_height: float = -999.0, visualonly: bool = false) -> void:
	_stamp_player_contact(world_position, collision_height, 0.7, 0.4, visualonly, 0.0)

func on_player_move(world_position: Vector3, collision_height: float = -999, visualonly: bool = false, disable_limit: bool = false) -> void:
	# The broad movement stamp targets half a metre above the player's feet.
	_stamp_player_contact(world_position, collision_height, 1.7, 0.85 if disable_limit else 0.5, visualonly, 0.5)

func _stamp_player_contact(world_position: Vector3, collision_height: float, diameter: float, max_depth: float, visualonly: bool, height_offset: float) -> void:
	var mode := eventmodes.visual if visualonly else eventmodes.normal
	if collision_height == -999.0:
		on_compression_event(world_position, max_depth, diameter, mode, true)
	else:
		_stamp_to_height(world_position, collision_height + height_offset, diameter, mode, true, max_depth)

func _local_height_at(world_position: Vector3, world_height: float) -> float:
	return to_local(Vector3(world_position.x, world_height, world_position.z)).y

## Convert the requested surface height directly to compression.
@rpc("any_peer", "call_local", "reliable")
func on_compression_event_auto_depth(world_position: Vector3, collision_height: float, radius: float, mode: eventmodes = eventmodes.normal, disable_propagate: bool = false) -> void:
	_stamp_to_height(world_position, collision_height, radius, mode, disable_propagate)

## Convert the event's lowest point to a target against the fixed snow base.
func _stamp_to_height(world_position: Vector3, world_height: float, diameter: float, mode: eventmodes, disable_propagate: bool, max_depth: float = 1.0) -> void:
	var height := _local_height_at(world_position, world_height)
	var depth := clampf(1.0 - height / SNOW_MAX_HEIGHT, 0.0, max_depth)
	if depth > 0.0:
		on_compression_event(world_position, depth, diameter, mode, disable_propagate)

## Integrate the storm rate once for both representations.
func on_accumulate_event(world_position: Vector3, radius: float, accumulation_intensity: float = 0.005, visualonly: bool = false, _is_large_event: bool = false) -> void:
	# Match the original collision refill strength on both the visible and physical snow.
	var amount := maxf(0.0, accumulation_intensity * get_physics_process_delta_time() * 2.55)
	var uv := world_to_tile_uv(world_position)
	GPU_snow_accumulation_event(uv, radius, amount)
	if not visualonly:
		CPU_queue_event_radial(uv, radius, amount, world_position, true, true)

## Auto depth supplies a world-space bottom. A normalized blast depth also caps compression.
func on_explosion(world_position: Vector3, radius: float, depth: float, autodepth: bool = false) -> void:
	if autodepth:
		on_compression_event_auto_depth(world_position, depth, radius)
	elif depth > 0.0:
		_stamp_to_height(world_position, world_position.y - depth * SNOW_MAX_HEIGHT, radius, eventmodes.normal, true, minf(depth, 1.0))

## Evaluate the compute shader's radial profile directly at collision vertices.
## The inherited event API supplies normalized depth and diameter in metres.
func CPU_queue_event_radial(local_uv: Vector2, radius: float, depth: float, _global_pos: Vector3 = Vector3.ZERO, _disable_propagate: bool = false, accumulate: bool = false) -> void:
	_queue_stamp(local_uv, radius, depth, accumulate)

## Direct legacy stamps return inclusive sample bounds. A negative size means no change.
func CPU_snow_compression_event_radial(local_uv: Vector2, radius: float, depth: float, accumulate: bool = false) -> Rect2i:
	var bounds := _queue_stamp(local_uv, radius, depth, accumulate)
	CPU_collision_update()
	return bounds

## Keep the legacy event keys alongside precomputed grid coordinates for routing.
func _queue_stamp(local_uv: Vector2, radius: float, depth: float, accumulate: bool) -> Rect2i:
	var empty := Rect2i(0, 0, -1, -1)
	if allocation_failed or no_collision or radius <= 0 or depth <= 0:
		return empty
	_apply_weather()
	var center := local_uv * Vector2(cells)
	var reach := radius * 0.5 / spacing
	var first := Vector2i((center - Vector2.ONE * reach).ceil()).max(Vector2i.ZERO)
	var last := Vector2i((center + Vector2.ONE * reach).floor()).min(cells)
	if first.x > last.x or first.y > last.y:
		return empty
	var bounds := Rect2i(first, last - first)
	var stamp := Vector4(center.x, center.y, reach, -depth if accumulate else depth)
	queued_events.append({&"local_uv": local_uv, &"radius": radius, &"depth": depth,
			&"accumulate": accumulate, &"stamp": stamp, &"bounds": bounds})
	collisions_changed = true
	return bounds

## Prevent legacy jobs from downsampling the chunked field.
func uses_chunk_collisions() -> bool:
	return true

## Legacy rectangular query used by SnowSurfaceManager.
func surface_half_extents() -> Vector2:
	return metres * 0.5

## The old radius argument denotes a diameter along both axes.
func exceeds_current_tile(radius: float, local_uv: Vector2) -> bool:
	var edge := local_uv.min(Vector2.ONE - local_uv) * metres
	return minf(edge.x, edge.y) < radius * 0.5

## Compatibility setup hooks keep the validated region and chunk layout intact.
func prepare_UV_local() -> void:
	UV_position = region.position

## Refresh the shared texture without replacing customized materials.
func prepare_material_UV() -> void:
	if material:
		material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)

## Unified surfaces never propagate to another reservation.
func prepare_neighbors() -> void:
	snow_tile_neightbors.clear()

## The inherited fixed-size shape must remain disabled.
func prepare_collisions() -> void:
	coliision.disabled = true

## Legacy initialization requests full snow on the configured grid.
func prepare_CPU_heightmaps() -> void:
	TMP_CPU_heightmap_reset(0.0)

## The unified grid already has collision resolution. Publish pending edits directly.
func CPU_heightmap_create_low_synchronous() -> void:
	CPU_collision_update()

## Legacy callers may request a rebuild for another body.
func CPU_heightmap_create_low(user: Snow_Tile) -> void:
	user.CPU_heightmap_create_low_synchronous()

## Publish edits without touching the old 13 by 13 shape.
func CPU_collision_update() -> void:
	_join()
	_dispatch()
	_join()
	for key in pending_shapes.keys():
		_publish_shape(key)
	scoop_hints.clear()
	CPU_important_update = false

## Explicit weather requests bypass the cadence.
func CPU_force_blizzard_collisions_update() -> void:
	CPU_collision_update()

## The legacy worker's live grid is now the sole authoritative metre grid.
func CPU_snow_accumulation_event_blizzard_flush(_snow_map: PackedFloat32Array) -> PackedFloat32Array:
	CPU_collision_update()
	return snow_map_CPU

## Accept direct neighbour calls without applying the legacy seam multiplier.
func CPU_neighbor_queue_event(local_uv: Vector2, radius: float, depth: float, global_pos: Vector3, accumulate: bool) -> void:
	CPU_queue_event_radial(local_uv, radius, depth, global_pos, true, accumulate)

## Preserve the original spelling and avoid the old six-metre center-distance cutoff.
func _on_neightbor_request_compression(world_position: Vector3, depth: float, radius: float, accumulate: bool) -> void:
	CPU_neighbor_queue_event(world_to_tile_uv(world_position), radius, depth, world_position, accumulate)

## Preserve the misspelled stormball entry point used by both projectiles.
func on_accumulative_exposion(world_position: Vector3, radius: float, accumulation_intensity: float, _autodepth: bool = false) -> void:
	on_accumulate_event(world_position, radius, accumulation_intensity, false, true)

## Also expose the corrected spelling for new callers.
func on_accumulative_explosion(world_position: Vector3, radius: float, accumulation_intensity: float, autodepth: bool = false) -> void:
	on_accumulative_exposion(world_position, radius, accumulation_intensity, autodepth)

## Visible rectangles retain their nodes across splits elsewhere in the tree.
var active: Dictionary[Rect2, MeshInstance3D] = {}
## Retired nodes remain bound to the plane of their depth for later reuse.
var pools: Array[Array] = []
## The next partition maps each normalized rectangle to its subdivision depth.
var partition: Dictionary[Rect2, int] = {}
## Last uploaded coarse-edge steps for surviving patches.
var seams: Dictionary[Rect2, Vector4] = {}
## Detect changes from the game's graphics settings even with a stationary camera.
var shadow_setting := -1

## Legacy request to refresh the current camera's partition and shadows.
func LOD_mesh_update() -> void:
	_update_tree()

## Keep unchanged nodes and only submit changed seams when the partition changes.
func _update_tree() -> void:
	var camera := get_viewport().get_camera_3d()
	var target := to_local(camera.global_position) if camera else Vector3.ZERO
	var shadows_changed := shadow_setting != SHADOW_quality
	if not shadows_changed and (levels == 0 or focus.distance_squared_to(target) < 1.0):
		return
	focus = target
	shadow_setting = SHADOW_quality
	partition.clear()
	_visit(Rect2(Vector2.ZERO, Vector2.ONE), 0)
	if not shadows_changed and leaves == partition.keys():
		return
	for rect in leaves:
		if partition.has(rect):
			continue
		var node := active[rect]
		node.hide()
		pools[planes.find(node.mesh)].append(node)
		active.erase(rect)
		seams.erase(rect)
	leaves.assign(partition.keys())
	visible_count = leaves.size()
	for rect in leaves:
		var level := partition[rect]
		var added := not active.has(rect)
		if added:
			active[rect] = _acquire_patch(rect, level)
		var patch := active[rect]
		if added or shadows_changed:
			patch.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if levels - level < SHADOW_quality else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		var step := rect.size.x * 0.501
		var center := rect.get_center()
		var strides := Vector4(
			_edge_stride(center + Vector2.LEFT * step, rect.size.x),
			_edge_stride(center + Vector2.RIGHT * step, rect.size.x),
			_edge_stride(center + Vector2.UP * step, rect.size.x),
			_edge_stride(center + Vector2.DOWN * step, rect.size.x))
		if added or seams[rect] != strides:
			patch.set_instance_shader_parameter("edge_strides", strides)
			seams[rect] = strides
		if added:
			patch.show()

## Check only aligned ancestors of the adjacent cell. Equal or finer edges need no stitch.
func _edge_stride(point: Vector2, width: float) -> float:
	var size := width * 2.0
	while size <= 1.0:
		if partition.has(Rect2((point / size).floor() * size, Vector2.ONE * size)):
			return size / width
		size *= 2.0
	return 1.0

## Collect the target leaves without changing any render nodes.
func _visit(rect: Rect2, level: int) -> void:
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	var size := rect.size * metres
	var gap := ((Vector2(focus.x, focus.z) - center).abs() - size * 0.5).max(Vector2.ZERO)
	if level < levels and gap.length_squared() + focus.y * focus.y < size.length_squared() * 0.5:
		for offset in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN, Vector2.ONE]:
			_visit(Rect2(rect.position + offset * rect.size * 0.5, rect.size * 0.5), level + 1)
		return
	partition[rect] = level

## Bind depth-specific resources once, normally while loading the field.
func _make_patch(level: int) -> MeshInstance3D:
	var patch := MeshInstance3D.new()
	patch.hide()
	patch.mesh = planes[level]
	patch.material_override = material
	patch.gi_mode = snow_mesh.gi_mode
	if lightmap_instance.is_valid():
		patch.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	patch.set_instance_shader_parameter("surface_bounds", Vector4(region.position.x, region.position.y, region.end.x, region.end.y))
	patch.set_instance_shader_parameter("snap_border", snap_border)
	patch.set_instance_shader_parameter("patch_segments", float(segments))
	patch.set_instance_shader_parameter("morph_levels", float(levels) if geomorph else 0.0)
	patch.set_instance_shader_parameter("root_distance", sqrt(metres.length_squared() * 0.5))
	patch.set_instance_shader_parameter("detail_repeats", metres / TILE_SIZE / region.size)
	patch.set_instance_shader_parameter("baked_ambient_fill", baked_ambient_fill if lightmap_instance.is_valid() else 0.0)
	patch.set_instance_shader_parameter("leaf_size", metres / (1 << level))
	patch.set_instance_shader_parameter("patch_extent", region.size / (1 << level))
	patch.set_instance_shader_parameter("lod_level", levels - level)
	add_child(patch)
	patches.append(patch)
	return patch

## Position the vertices and their culling bounds together, leaving each mesh at the
## body origin. Reused leaves must never interpolate between unrelated positions.
func _acquire_patch(rect: Rect2, level: int) -> MeshInstance3D:
	var patch: MeshInstance3D = _make_patch(level) if pools[level].is_empty() else pools[level].pop_back()
	var center := (rect.get_center() - Vector2.ONE * 0.5) * metres
	patch.set_instance_shader_parameter("patch_center", center)
	var size := rect.size * metres
	var corner := center - size * 0.5
	patch.custom_aabb = AABB(Vector3(corner.x, 0, corner.y), Vector3(size.x, SNOW_MAX_HEIGHT, size.y))
	patch.set_instance_shader_parameter("UV_local_coordinates", local_to_atlas_uv(rect.position))
	if lightmap_instance.is_valid():
		# A reused leaf must sample its new footprint in the same field-wide bake.
		var patch_lightmap := Rect2(
			lightmap_rect.position + rect.position * lightmap_rect.size,
			rect.size * lightmap_rect.size
		)
		RenderingServer.instance_geometry_set_lightmap(
			patch.get_instance(), lightmap_instance, patch_lightmap, lightmap_slice
		)
	return patch

## Deprecated viewport-era visual stamp. The atlas manager schedules the draw.
func snow_compression_event(local_uv: Vector2, radius: float, depth: float = 1.0) -> Error:
	return GPU_snow_compression_event(local_uv, radius, depth)

## Deprecated synchronous CPU-only stamp.
func CPU_snow_compression_event(local_uv: Vector2, radius: float, depth: float) -> Error:
	CPU_snow_compression_event_radial(local_uv, radius, depth)
	return OK

## Deprecated downsampling hook. Shapes already use native sample spacing.
func CPU_create_low_res_heightmap() -> void:
	CPU_collision_update()

## Deprecated publication hook.
func update_collision() -> void:
	CPU_collision_update()

## Deprecated queue drain for callers that require immediate physics.
func flush_queued_compression_events() -> void:
	CPU_collision_update()
