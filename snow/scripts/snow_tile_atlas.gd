class_name LegacySnowTile
extends "snow_surface.gd"
## The original fixed 6 m snow tile. No current map uses it. New maps use [code]unified_snow.gd[/code].
##
## Tiles sit on a 16 × 16 grid inside one atlas and relay their stamps to other peers through
## [code]Snowsurfacenetworkmanager[/code]. That relay is why the editing functions take an extra [param skip_relay],
## which only the relay itself and tile-to-tile calls should set.[br]
## World positions, local tile UVs and packed atlas UVs are separate coordinate systems.

## Identifies the tile on every peer. Derived from its grid position.
var tile_id: int
## Relay script, for its event names.
const Relay := preload("../singletons/snowsurfacenetworkmanager.gd")

static var instance_count : int = 0
static var instances_updating_collisions_this_frame : int = 0
static var cached_camera : Camera3D

var cached_distance_to_cam : float
const MAX_COLLISION_UPDATES_PER_FRAME : int = 32
const CPU_HEIGHTMAP_RESOLUTION : int = 32
const CPU_HEIGHTMAP_RESOLUTION_REDUCED : int = 13
const CPU_HEIGHTMAP_SCALE : float = 0.5
## Guards queued_stamps between the main thread and the workers.
var queue_mutex := Mutex.new()
## Guards collision_grid_reduced the same way.
var grid_mutex := Mutex.new()

static var snow_mesh_material : ShaderMaterial = preload("../../snow/snow meshes/snow-shader-material.tres")

var mesh_high : PlaneMesh = preload("../../snow/snow meshes/high-quality-plane.tres")
var mesh_med :  PlaneMesh = preload("../../snow/snow meshes/medium-quality-mesh.tres")
var mesh_low :PlaneMesh = preload("../../snow/snow meshes/low-quality-mesh.tres")
var mesh_lowst :  PlaneMesh = preload("../../snow/snow meshes/lowest-quality-mesh.tres")
var mesh_lowsp : PlaneMesh = preload("../../snow/snow meshes/lowestest-quality-mesh.tres")
var mesh_lowmx : PlaneMesh = preload("../../snow/snow meshes/lowestestest-quality-mesh.tres")


@export var snow_tile : PackedScene
@export_category("Debug")
@export var debug_step := false
@export var debug_propagate_large_area := false


var ticks := 0

#region GPU atlas local coordinates
var UV_position : Vector2
const UV_RATIO := 0.0625 # 128 / 2048, ALERT not done real time for floating point precision reasons 
const UV_REDUCTOR_RATIO := 0.5 / TILE_SIZE #infinite fraction, better done once.
##Multiply by this constant the diameter of an event for a proper size.
const TO_ATLAS_UV_RADIUS_RATIO := UV_REDUCTOR_RATIO * UV_RATIO
#endregion

#region CPU side snow height map
## Compression-resolution heights in collision cells, 32 × 32.
var collision_grid: PackedFloat32Array
## The same heights reduced to the 13 × 13 collision shape.
var collision_grid_reduced: PackedFloat32Array
## True while the reduced grid differs from the collision shape.
var collisions_changed : bool = true
##set to true if something important must be updated.
var publish_requested : bool = false

var neighbor_tiles : Array[LegacySnowTile]
#endregion
#region blizzard
var pending_snowfall : float = 0.0
var blizzard_time_offset : int = 0
var time_since_blizzard : int = 0
##ticks before the tile is forced to update its collisions due to blizzards.
const TIME_BEFORE_FORCE_BLIZZARD_UPDATE : int = 120
#endregion
#region LOD data
const LOD_1_DIST : float = 8.0 * 8.0
const LOD_2_DIST : float = 16.0 * 16.0
const LOD_3_DIST : float = 32.0 * 32.0
const LOD_4_DIST : float = 64.0 * 64.0
const LOD_5_DIST : float = 128.0 * 128.0
const LOD_6_DIST : float = 256.0 * 256.0
static var resolution_factor : float = 1.0
const FHD_FACTOR : float = 1.0
const QHD_FACTOR : float = 1.0 + 1.0/3.0
const UHD_FACTOR : float = 2.0

#endregion

static var _axis_indices: Array[Array] = [] # _axis_indices[dst_index] = Array[int] of src indices

var pending_position : Vector3 = Vector3(0.0, -99999, 0.0)
var queued_stamps : Array[Dictionary] = []

#endregion
@export_category("Transform")
##should the shear be compensated, that is, the tile is lifted an amount equal to the tile's size multiplied by the shear.
@export var vertical_shear_correction : bool = false

# Called when the node enters the scene tree for the first time.
## Initialize tile state and register with the surface manager.
func _ready() -> void:
	if pending_position.y > -9999:
		global_position = pending_position
	prepare_collisions()
	prepare_CPU_heightmaps()
	instance_count += 1
	prepare_UV_local()
	prepare_material_UV()
	prepare_material_static()
	prepare_LOD_factor()
	SnowSurfaceManager.register_surface(self)
	Snowsurfacenetworkmanager.tiles_by_id[tile_id] = self
	get_viewport().size_changed.connect(_on_size_changed)
	#checks
	if global_rotation != Vector3.ZERO:
		no_collision = true
	if !debug_step:
		set_process_unhandled_input(false)
	if no_collision:
		push_warning("COLLISIONS DISABLED")
	
	height_collision.disabled = false
	debug_propagate()
	prepare_shear_transform()
	
var resfactorready : bool = false
## Prepare distance scaling for mesh detail.
func prepare_LOD_factor() -> void:
	if resfactorready:
		return
	var resolution : Vector2i = DisplayServer.window_get_size(0)
	var render_scale : float = get_viewport().scaling_3d_scale
	match resolution.y * render_scale:
		1080 or 1200:
			resolution_factor = FHD_FACTOR
			return
		1440 or 1600:
			resolution_factor = QHD_FACTOR
			return
		2160 or 2400:
			resolution_factor = UHD_FACTOR
			return
		_:
			var proportion_factor: float = (resolution.y * render_scale) / 1080.0
			resolution_factor = proportion_factor
	resfactorready = true

	
	
	#resolution_factor *= resolution_factor
		
			
## Advance tile work and refresh distance-dependent detail.
func _physics_process(delta: float) -> void:
	#material_setup = false
	#prepare_material_static()
	ticks += 1
	if instances_updating_collisions_this_frame != 0:
		instances_updating_collisions_this_frame = 0
	var has_pending_work : bool = (collisions_changed == true and queued_stamps.size() > 0) or publish_requested 
	if has_pending_work:
		SnowSurfaceThreadManager.enqueue_tile(self)
		publish_requested = false

	if ticks % collision_update_ratio == 0 and collisions_changed == true:
		ticks = 0
		if !use_thread:
			_rebuild_reduced_grid()
		var tries : int = 0
		while instances_updating_collisions_this_frame >= MAX_COLLISION_UPDATES_PER_FRAME and tries < 9:
			#print("deferring collisions update")
			await get_tree().physics_frame
		
		publish_collision_now.call_deferred()
	
	if SnowSurfaceManager.blizzard_active:
		var full_height : float = SNOW_MAX_HEIGHT / CPU_HEIGHTMAP_SCALE
		pending_snowfall += SnowSurfaceManager.blizzard_accumulation_rate * delta * full_height
	if pending_snowfall:
		time_since_blizzard += 1
	
	if ticks % 15 == 0:
		update_level_of_detail()
	elif (ticks + 1 )% 15 == 0:
		_request_snowfall_update()
	
## builds performance weights for the CPU heightmap dimensions, making it run faster. only needs to run once per game.
static func prepare_axis_indices(src_size: int, dst_size: int) -> void:
	_axis_indices.clear()
	_axis_indices.resize(dst_size)
	var _scale: float = float(src_size) / float(dst_size)

	for dc in dst_size:
		var x0: int = int(floor(dc * _scale))
		var x1: int = int(ceil((dc + 1) * _scale))
		var indices: Array[int] = []
		for sx in range(x0, min(x1, src_size)):
			indices.append(sx)
		_axis_indices[dc] = indices

#func start_thread() -> void:
	#if thread_started:
		#return
	#CPU_grid_thread.start(_thread_process)
	#thread_started = true

##creates the shear.
func prepare_shear_transform() -> void:
	var shear_basis := Basis.IDENTITY
	shear_basis.x.y = x_axis_shear
	shear_basis.z.y = z_axis_shear
	if debug_print and (x_axis_shear or z_axis_shear):
		printt("sheared by ", x_axis_shear, z_axis_shear)
	snow_mesh.basis = shear_basis
	if vertical_shear_correction:
		global_position.y += TILE_SIZE * 0.5 * (x_axis_shear + z_axis_shear)

##prepares the index of the tile and its position within the snow atlas.
func prepare_UV_local() -> void:
	var index : Vector2i = Vector2i(int(global_position.x / 6 + 8), int(global_position.z / 6 + 8))
	UV_position = index * UV_RATIO
	tile_id = index.x * 100000 + index.y
	if debug_print:
		print("position is ", UV_position)
		

##prepares all CPU high and low heightmaps with proper resolution.
func prepare_CPU_heightmaps() -> void:
	collision_grid.resize(CPU_HEIGHTMAP_RESOLUTION * CPU_HEIGHTMAP_RESOLUTION)
	for x in collision_grid.size():
		collision_grid[x] = SNOW_MAX_HEIGHT / height_collision.scale.x
	collision_grid_reduced.resize(CPU_HEIGHTMAP_RESOLUTION_REDUCED*CPU_HEIGHTMAP_RESOLUTION_REDUCED)
	prepare_axis_indices(CPU_HEIGHTMAP_RESOLUTION, CPU_HEIGHTMAP_RESOLUTION_REDUCED)
	_rebuild_reduced_grid()

##Makes unique UV for this tile's ID.
func prepare_material_UV() -> void:
	#NOTE: snow mesh material must be loaded prior.
	snow_mesh.set_surface_override_material(0, snow_mesh_material)
	snow_mesh.set_instance_shader_parameter("UV_local_coordinates", UV_position)


static var material_setup : bool = false
## Configure static material parameters.
static func prepare_material_static() -> void:
	if material_setup == false:
		snow_mesh_material.set_shader_parameter("snow_tex", SnowComputeManager.displayed_atlas_texture_wrapper)
		snow_mesh_material.set_shader_parameter("max_height", SNOW_MAX_HEIGHT)
		material_setup = true

##Makes a unique heightmap for the tile
func prepare_collisions() -> void:
	var shape := HeightMapShape3D.new()
	shape.map_depth = CPU_HEIGHTMAP_RESOLUTION_REDUCED
	shape.map_width = CPU_HEIGHTMAP_RESOLUTION_REDUCED
	height_collision.shape = shape

## Discover adjacent surfaces for propagation.
func prepare_neighbors() -> void:
	#print("preparing neighbors.")
	var pos : Vector3i = position.round()
	for surface in SnowSurfaceManager.surfaces:
		var x := surface as LegacySnowTile
		if x == null or x == self:
			continue
		var xpos : Vector3i = x.position.round()
		var delta : Vector3i = pos - xpos
		
		var x_neighbor : bool = absi(delta.x) <= 6
		var z_neighbor : bool = absi(delta.z) <= 6
		
		if x_neighbor and z_neighbor:
			neighbor_tiles.append(x)
			
	#prints(self.name, " found ", neighbor_tiles.size(), " neighbors.")


var LOD: int = 0
## Select geometry detail from camera distance.
func update_level_of_detail() -> void:
	var _LOD : int
	#more than 20m away
	var cam : Camera3D = _get_camera_3d()
	if !cam:
		return
	var distance: float = _get_camera_distance()
	if distance > LOD_5_DIST * resolution_factor:
		_LOD = 5
	elif distance > LOD_4_DIST * resolution_factor:
		_LOD = 4
	elif distance > LOD_3_DIST * resolution_factor:
		_LOD = 3
	elif distance > LOD_2_DIST * resolution_factor:
		_LOD = 2
	elif distance > LOD_1_DIST * resolution_factor:
		_LOD = 1
	else:
		_LOD = 0

	
	if _LOD == LOD:
		return
	LOD = _LOD
	var mesh : PlaneMesh
	match LOD:
		0: mesh = mesh_high #high density mesh for your usual stuff
		1: mesh = mesh_med #medium density mesh when you get farther
		2: mesh = mesh_low #low density mesh when you get far
		3: mesh = mesh_lowst #lower lower density when you're really distant
		4: mesh = mesh_lowsp #almost no quality when you're super far
		5: mesh = mesh_lowmx  #no quality at all.
		#most of the higher LOD values really only exist for low resolution, where having tiny LODs kinda matter when the pixelation makes that you 
		#can't see more than 30 meters in HD.
	if LOD >= shadow_quality:
		snow_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	else:
		snow_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	snow_mesh.mesh = mesh
	#print("did some LOD stuff")
	snow_mesh.set_instance_shader_parameter("lod_level", LOD)

## Draw one circular stamp on the visible atlas only.
func stamp_visual(local_uv: Vector2, diameter: float, depth: float, add := false) -> void:
	var atlas_uv : Vector2 = local_to_atlas_uv(local_uv)
	var atlas_radius : float = diameter * TO_ATLAS_UV_RADIUS_RATIO
	SnowComputeManager.request_stamp(atlas_uv, atlas_radius, depth, int(add))

## True while a stamp still waits for a worker.
func has_pending_edits() -> bool:
	return not queued_stamps.is_empty()

## Force pending storm changes into physics.
func _request_snowfall_update() -> void:
	if pending_snowfall == 0.0:
		return
	var final_blizzard_ticks : float = time_since_blizzard
	if blizzard_time_offset == 0:
		blizzard_time_offset = randi_range(-128, 128)
	final_blizzard_ticks += blizzard_time_offset
	var cam_dist : float = _get_camera_distance()
	var time_before_force : float = TIME_BEFORE_FORCE_BLIZZARD_UPDATE
	
	if cam_dist > LOD_3_DIST:
		time_before_force *= 2.0
	elif cam_dist > LOD_2_DIST:
		time_before_force *= 1.5
	elif cam_dist > LOD_1_DIST:
		time_before_force *= 1.2
	
	if final_blizzard_ticks > time_before_force:
		publish_requested = true
	
	
	
##to be called by a worker thread.
static func process_queued_stamps(user : LegacySnowTile) -> void:
	user.queue_mutex.lock()
	var q : Array[Dictionary] = user.queued_stamps.duplicate()
	user.queued_stamps.clear()
	
	user.queue_mutex.unlock()

	var dirty_min_x : int = CPU_HEIGHTMAP_RESOLUTION
	var dirty_max_x : int = -1
	var dirty_min_y : int = CPU_HEIGHTMAP_RESOLUTION
	var dirty_max_y : int = -1

	for x in q:
		var touched : Rect2i = user._stamp_collision_grid(x[&"local_uv"] as Vector2, x[&"diameter"] as float, x[&"depth"] as float, x[&"accumulate"] as bool)
		if touched.size.x < 0 or touched.size.y < 0:
			continue
		dirty_min_x = mini(dirty_min_x, touched.position.x)
		dirty_max_x = maxi(dirty_max_x, touched.position.x + touched.size.x)
		dirty_min_y = mini(dirty_min_y, touched.position.y)
		dirty_max_y = maxi(dirty_max_y, touched.position.y + touched.size.y)
	

	var blizzard_offset : float = user.pending_snowfall
	var final_reduced : PackedFloat32Array = LegacySnowTile.downsample_max_pool_region(
		user.collision_grid,
		CPU_HEIGHTMAP_RESOLUTION,
		CPU_HEIGHTMAP_RESOLUTION_REDUCED,
		user.collision_grid_reduced,
		dirty_min_x, dirty_max_x,
		dirty_min_y, dirty_max_y,
		blizzard_offset
	)
	final_reduced = user.apply_shear_to_heightmap(final_reduced)
	if blizzard_offset:
		user.collision_grid = user._flush_snowfall(user.collision_grid)
	
	user.grid_mutex.lock()
	user.collision_grid_reduced = final_reduced
	user.grid_mutex.unlock()
	user.collisions_changed = true


##Notes into a queue the pending snow events if threading is enabled. this queue is then handled by dedicated threads and translated into the CPU collision array.
func queue_collision_stamp(local_uv : Vector2, diameter: float, depth : float, global_pos : Vector3 = Vector3.ZERO,  disable_propagate: bool = false, accumulate : bool = false) -> void:
	#print("event at ", global_pos)
	if use_thread:
		queue_mutex.lock()
		queued_stamps.append({
			&"local_uv" : local_uv,
			&"diameter" : diameter,
			&"depth" : depth,
			&"accumulate" : accumulate,
		})
		collisions_changed = true
		queue_mutex.unlock()

	else:
		push_warning("WARNING: threading is disabled, collisions may incurr performance costs")
		_stamp_collision_grid(local_uv, diameter, depth, accumulate)
	#if the diameter is too big, tell nearby snow tiles to register as well.
	if disable_propagate:
		#print("canceled propagate.")
		return
	
	if exceeds_current_tile(diameter, local_uv):
		#print("tile needs propagation")
		#print("has ", neighbor_tiles.size(), " neighbors")
		for x : LegacySnowTile in neighbor_tiles:
			#print("this tile has ", neighbor_tiles.size(), " neighbors")
			x._on_neighbor_requested_stamp(global_pos, depth, diameter ,accumulate)
			#print("called neighbor tiles to finish.")

##Call if a neighbor had requested the snow event.
func _queue_neighbor_stamp(local_uv : Vector2, diameter: float, depth : float, global_pos : Vector3, accumulate : bool) -> void:
	#printt("neighbor is computing compression.", local_uv, diameter, depth, global_pos, true, accumulate)
	queue_collision_stamp(local_uv, diameter, depth * 1.6, global_pos, true, accumulate) # depth is exaggerated because imprecision makes neighboring tiles have weaker compute.
	#print("prepared neighbor event successfully")
##Simulates a circular snow event on the CPU side. Set accumulate to true to simulate snow accumulation. TODO: mutex when forcing a snow state change via debugs.
func _stamp_collision_grid(local_uv : Vector2, diameter: float, depth : float, accumulate : bool = false) -> Rect2i:
	if no_collision:
		return Rect2i()
	
	if !use_thread:
		collisions_changed = true
	var grid_res := CPU_HEIGHTMAP_RESOLUTION
	# Preserve legacy footprint tuning only for compression.
	if not accumulate:
		depth *= 1.2
		if diameter <= 1.55:
			diameter *= 1.5
	var falloff_radius : float = diameter * UV_REDUCTOR_RATIO
	
	var center_x : float = local_uv.x * (grid_res - 1)
	var center_y : float = local_uv.y * (grid_res - 1)
	var cell_radius : float = falloff_radius * (grid_res - 1)
	# checks the boundaries of the snow event.
	var min_x : int = max(0, int(floor(center_x - cell_radius)))
	var max_x : int = min(grid_res - 1, int(ceil(center_x + cell_radius)))
	var min_y : int = max(0, int(floor(center_y - cell_radius)))
	var max_y : int = min(grid_res - 1, int(ceil(center_y + cell_radius)))
	var full_height : float = SNOW_MAX_HEIGHT / CPU_HEIGHTMAP_SCALE
	
	if accumulate: #I added a plus to target height to simulate accumulation.
		for gy in range(min_y, max_y + 1):
			for gx in range(min_x, max_x + 1):
				var grid_uv : Vector2 = Vector2(float(gx), float(gy)) / float(grid_res - 1)
				var dist : float = grid_uv.distance_to(local_uv)
				if dist < falloff_radius:
					var influence : float = smoothstep(0.0, 1.0, 1.0 - (dist / falloff_radius))
					var idx : int = gy * grid_res + gx
					var target_height : float = clamp(collision_grid[idx] + depth * influence, 0.0, full_height)
					collision_grid[idx] = max(collision_grid[idx], target_height)
		return Rect2i(min_x, min_y, max_x - min_x, max_y - min_y)
		
	for gy in range(min_y, max_y + 1):
		for gx in range(min_x, max_x + 1):
			var grid_uv : Vector2 = Vector2(float(gx), float(gy)) / float(grid_res - 1)
			var dist : float = grid_uv.distance_to(local_uv)
			if dist < falloff_radius:
				var influence : float = smoothstep(0.0, 1.0, 1.0 - (dist / falloff_radius))
				var idx : int = gy * grid_res + gx
				var target_height : float = clamp(full_height * (1.0 - depth * influence), 0.0, full_height)
				collision_grid[idx] = min(collision_grid[idx], target_height)

	return Rect2i(min_x, min_y, max_x - min_x, max_y - min_y)

## Commit accumulated weather to collision heights.
func _flush_snowfall(snow_map : PackedFloat32Array) -> PackedFloat32Array:
	time_since_blizzard = 0
	blizzard_time_offset = 0
	var blizzard_accumulation : float = pending_snowfall
	if blizzard_accumulation == 0.0:
		return snow_map
	var full_height: float = SNOW_MAX_HEIGHT / CPU_HEIGHTMAP_SCALE

	var final_grid : PackedFloat32Array = snow_map
	
	pending_snowfall = 0.0
	for x in final_grid.size():
		final_grid[x] = clampf(final_grid[x] + blizzard_accumulation, 0.0, full_height)
	return final_grid


##Generates a lower resolution heightmap for the collision system, synchronously.
##Meant to be called only from the non-threaded path. Threaded version will be
##a separate function once that system is rebuilt.
func _rebuild_reduced_grid() -> void:
	if collisions_changed == false:
		return
	collision_grid_reduced = downsample_max_pool(collision_grid, CPU_HEIGHTMAP_RESOLUTION, CPU_HEIGHTMAP_RESOLUTION_REDUCED)
	collision_grid_reduced = apply_shear_to_heightmap(collision_grid_reduced)

##resets heightmaps to whatever. should be threaded if final.
func reset_collision_heights(value : float) -> void:
	#print("value is ", value)
	value = (SNOW_MAX_HEIGHT/ CPU_HEIGHTMAP_SCALE) * (1.0 - value) * 1
	#print("calculated value is ", value)
	#if thread_started:
		#while WorkerThreadPool.is_task_completed(CPU_workerthread_task_id) == false:
			#await get_tree().physics_frame
	collisions_changed = true
	#print("resetting CPU array")
	collision_grid.fill(value)
	pending_snowfall = 0.0
	collision_grid_reduced.fill(value)
	#you need to do it right after.
	publish_collision_now()
	
##Pushes the current low-res heightmap into the collision shape.
##Synchronous — assumes collision_grid_reduced is already up to date
##(i.e. CPU_create_low_res_heightmap_synchronous already ran this update cycle).
func publish_collision_now() -> void:
	if !collisions_changed:
		return
	instances_updating_collisions_this_frame += 1
	var heightmap : HeightMapShape3D = height_collision.shape
	if grid_mutex.try_lock() == false:
		return #jfc just cancel if it's busy lol unlucky
	heightmap.map_data = collision_grid_reduced
	grid_mutex.unlock()
	if debug_print:
		print("updated collisions")
	collisions_changed = false

##Converts the world coordinates into UV's for the specified tile.
func world_to_surface_uv(world_position : Vector3) -> Vector2:
	var local_pos: Vector3 = to_local(world_position)
	var u : float = (local_pos.x / TILE_SIZE) + 0.5
	var v : float = (local_pos.z / TILE_SIZE) + 0.5
	
	return Vector2(u, v)

##returns the UV coordinates in the atlas's scope.
func local_to_atlas_uv(local_uv : Vector2) -> Vector2:
	return UV_position + (local_uv * UV_RATIO)

## Horizontal half-size for diameter queries, overridden by rectangular fields.
func half_extents() -> Vector2:
	return Vector2.ONE * (TILE_SIZE * 0.5)

## Check whether the requested diameter overlaps a tile boundary.
func exceeds_current_tile(diameter: float, local_uv: Vector2) -> bool:
	var rad : float = diameter / (TILE_SIZE * 2.0)
	var inside_x : bool = local_uv.x >= rad and local_uv.x <= 1.0 - rad
	var inside_y : bool = local_uv.y >= rad and local_uv.y <= 1.0 - rad
	return not (inside_x and inside_y)
##Calculates the shear vertical offset of any given LOCAL point of the tile.
func apply_shear_to_heightmap(heightmap_reduced: PackedFloat32Array, shear_x: float = x_axis_shear, shear_z: float = z_axis_shear) -> PackedFloat32Array:
	if shear_x == 0.0 and shear_z == 0.0:
		return heightmap_reduced
	#if debug_print:
		#print("applying shear")
	var grid_res : int = CPU_HEIGHTMAP_RESOLUTION_REDUCED
	var result : PackedFloat32Array = heightmap_reduced.duplicate()
	#the collision is scaled down by 0.75 for better density. sorry!
	var effective_tile_size : float = (TILE_SIZE) / CPU_HEIGHTMAP_SCALE

	for gz in range(grid_res):
		for gx in range(grid_res):
			# convert grid index to local tile-space position, centered on the tile
			var local_u : float = float(gx) / float(grid_res - 1) # 0 to 1
			var local_v : float = float(gz) / float(grid_res - 1) # 0 to 1
			var local_x : float = (local_u - 0.5) * effective_tile_size
			var local_z : float = (local_v - 0.5) * effective_tile_size

			var shear_offset : float = (shear_x * local_x) + (shear_z * local_z)

			var idx : int = gz * grid_res + gx
			result[idx] += shear_offset

	return result

#region Editing snow

## Press a footprint. Tiles have no depth limit for steps with a contact height.
func stamp_footstep(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false, skip_relay := false) -> void:
	var local_uv := world_to_surface_uv(world_position)
	if not skip_relay:
		Snowsurfacenetworkmanager.queue_event(self, Relay.SnowEvent.STEP, world_position, contact_height, 0.7)
	var depth := 0.4
	if contact_height != NO_CONTACT_HEIGHT:
		depth = _depth_at_height(world_position, contact_height)
	stamp_visual(local_uv, 0.7, depth)
	if not visual_only:
		queue_collision_stamp(local_uv, 0.7, depth, world_position)

## Press the trail of a moving body.
func stamp_trail(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false, deep := false, skip_relay := false) -> void:
	var local_uv := world_to_surface_uv(world_position)
	var depth := 2.0
	if not skip_relay:
		Snowsurfacenetworkmanager.queue_event(self, Relay.SnowEvent.TRAIL, world_position, contact_height, 1.7 if deep else 0.0)
	if contact_height != NO_CONTACT_HEIGHT:
		var limit := 0.85 if deep else 0.5
		var sheared_height := shear_height_offset(Vector3(world_position.x, global_position.y, world_position.z))
		depth = clampf(1.0 - (contact_height - (sheared_height - 0.5)) / SNOW_MAX_HEIGHT, 0.0, limit)
	stamp_visual(local_uv, 1.7, depth)
	if not visual_only:
		queue_collision_stamp(local_uv, 1.7, depth, world_position)

## Blast a crater across every tile it reaches. Neighbours press slightly deeper because they lose some height.
## These tiles do not support [param _raised].
func dig_crater(world_position: Vector3, diameter: float, depth: float, depth_is_height := false, _raised := 0.0, skip_relay := false) -> void:
	if not skip_relay:
		Snowsurfacenetworkmanager.queue_event(self, Relay.SnowEvent.CRATER, world_position, depth, diameter)
	for surface in SnowSurfaceManager.get_surfaces_in_radius(world_position, diameter):
		var tile := surface as LegacySnowTile
		if tile == null:
			continue
		var tile_depth := depth * (1.0 if tile == self else 1.12)
		if depth_is_height:
			tile.compress_to_height(world_position, tile_depth, diameter, StampMode.BOTH, 0.0, true, true)
		else:
			tile.compress_by_depth(world_position, tile_depth, diameter, StampMode.BOTH, 0.0, true, true)

## Raise snow for one physics tick. All tiles share one atlas, so only the collision fans out across the footprint.
func add_snow(world_position: Vector3, diameter: float, rate := 0.005, visual_only := false, skip_relay := false) -> void:
	if not skip_relay:
		Snowsurfacenetworkmanager.queue_event(self, Relay.SnowEvent.ADD, world_position, rate, diameter)
	var amount := maxf(0.0, rate * get_physics_process_delta_time())
	stamp_visual(world_to_surface_uv(world_position), diameter, amount, true)
	if visual_only:
		return
	for surface in SnowSurfaceManager.get_surfaces_in_radius(world_position, diameter * 0.5):
		var tile := surface as LegacySnowTile
		if tile:
			tile.queue_collision_stamp(tile.world_to_surface_uv(world_position), diameter,
					amount * SNOW_MAX_HEIGHT / CPU_HEIGHTMAP_SCALE, world_position, true, true)

## Press snow down to a world-space height. [param keep_to_tile] stops the stamp from reaching neighbouring tiles.
func compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH, _displaced := 0.0, keep_to_tile := false, skip_relay := false) -> void:
	compress_by_depth(world_position, _depth_at_height(world_position, height) * 1.1, diameter, mode, 0.0, keep_to_tile, skip_relay)

## Press snow down to a normalized depth. [param keep_to_tile] stops the stamp from reaching neighbouring tiles.
func compress_by_depth(world_position: Vector3, depth: float, diameter: float, mode := StampMode.BOTH, _displaced := 0.0, keep_to_tile := false, skip_relay := false) -> void:
	var local_uv := world_to_surface_uv(world_position)
	if not skip_relay:
		Snowsurfacenetworkmanager.queue_event(self, Relay.SnowEvent.COMPRESSION, world_position, depth, diameter)
	if mode != StampMode.COLLISION:
		stamp_visual(local_uv, diameter, depth)
	if mode != StampMode.VISUAL:
		queue_collision_stamp(local_uv, diameter, depth, world_position, keep_to_tile)

## Normalized depth of a world-space height below this tile's full, possibly sheared, snow.
func _depth_at_height(world_position: Vector3, height: float) -> float:
	var sheared_height := shear_height_offset(Vector3(world_position.x, global_position.y, world_position.z))
	return clampf(1.0 - (height - sheared_height) / SNOW_MAX_HEIGHT, 0.0, 1.0)

#endregion

##Called by other tiles if their compression event is too big for just them. only logic.
func _on_neighbor_requested_stamp(world_position: Vector3, depth: float, diameter: float, accumulate : bool) -> void:
	var demi_rad : float = diameter / 2.0
	var max_distance_squared : float = pow(4.24, 2.0) + pow(demi_rad, 2.0)
	if world_position.distance_squared_to(global_position) > max_distance_squared:
		#print("neighbor rejected event, too far")
		return
	#print("neighbor accepted event.")
	var local_uv : Vector2 = world_to_surface_uv(world_position)
	_queue_neighbor_stamp(local_uv, diameter, depth, world_position, accumulate) #true to prevent infinite recursion.
	publish_requested = true


# Runtime downsample — picks max value per output cell, no per-call float math.
# src: PackedFloat32Array, flattened src_size x src_size grid, index = y * src_size + x
# use_min: set true if your depressions are stored as negative values and you want
#          the deepest point preserved instead of the highest peak
## Reduce the full square buffer by block extrema. use_min reverses the selection.
static func downsample_max_pool(src: PackedFloat32Array, src_size: int, dst_size: int, use_min: bool = false) -> PackedFloat32Array:
	
	#lprint("main thread id: ", OS.get_main_thread_id(), " | this thread id: ", OS.get_thread_caller_id())
	# pass 1: rows
	var pass1: PackedFloat32Array = PackedFloat32Array()
	pass1.resize(src_size * dst_size)
	for r in src_size:
		var row_offset: int = r * src_size
		var dst_offset: int = r * dst_size
		for dc in dst_size:
			var best: float = INF if use_min else -INF
			for sx in _axis_indices[dc]:
				var v: float = src[row_offset + sx]
				if use_min:
					best = min(best, v)
				else:
					best = max(best, v)
			pass1[dst_offset + dc] = best

	# pass 2: columns
	var dst: PackedFloat32Array = PackedFloat32Array()
	dst.resize(dst_size * dst_size)
	for dr in dst_size:
		for dc in dst_size:
			var best: float = INF if use_min else -INF
			for sy in _axis_indices[dr]:
				var v: float = pass1[sy * dst_size + dc]
				if use_min:
					best = min(best, v)
				else:
					best = max(best, v)
			dst[dr * dst_size + dc] = best
	return dst

## Reuse prior reduced samples outside changed bounds and account for blizzard offset.
static func downsample_max_pool_region(src: PackedFloat32Array, src_size: int, dst_size: int, prev_dst: PackedFloat32Array, dirty_min_x: int, dirty_max_x: int, dirty_min_y: int, dirty_max_y: int, blizzard_offset: float = 0.0, use_min: bool = false) -> PackedFloat32Array:
	
	if dirty_max_x < dirty_min_x or dirty_max_y < dirty_min_y:
		if blizzard_offset == 0.0:
			return prev_dst

	var dst: PackedFloat32Array = prev_dst

	if dst.size() != dst_size * dst_size:
		dst.resize(dst_size * dst_size)
	var full_height : float = SNOW_MAX_HEIGHT / CPU_HEIGHTMAP_SCALE

	var blizzard_active: bool = blizzard_offset != 0.0

	for dr in dst_size:
		var row_indices: Array[int] = _axis_indices[dr]
		var row_intersects: bool = false

		for sy in row_indices:
			if sy >= dirty_min_y and sy <= dirty_max_y:
				row_intersects = true
				break

		for dc in dst_size:
			var index: int = dr * dst_size + dc

			if !row_intersects:
				if blizzard_active:
					dst[index] += blizzard_offset
					dst[index] = clamp(dst[index], 0.0, full_height)
				continue

			var col_indices: Array[int] = _axis_indices[dc]
			var col_intersects: bool = false

			for sx in col_indices:
				if sx >= dirty_min_x and sx <= dirty_max_x:
					col_intersects = true
					break

			if !col_intersects:
				if blizzard_active:
					dst[index] = clampf(dst[index] + blizzard_offset, 0.0, full_height)
					
				continue

			var best: float = INF if use_min else -INF

			for sy in row_indices:
				var row_offset: int = sy * src_size

				for sx in col_indices:
					var v: float = src[row_offset + sx]

					if use_min:
						best = minf(best, v)
					else:
						best = maxf(best, v)

			dst[index] = clamp(best, 0.0, full_height)

	return dst


## Leave shared tracking and the relay.
func _exit_tree() -> void:
	Snowsurfacenetworkmanager.tiles_by_id.erase(tile_id)
	super()

## Finish setup once all surfaces exist.
func _on_all_tiles_ready() -> void:
	#print("got tile ready!!!")
	prepare_neighbors()
##Creates a 96x96 meter region filled with snow. this is the current largest possible snow region available due to space constraints. 
##Any bigger will cause UV boundary issues and not retain information.
func debug_propagate() -> void:
	if debug_propagate_large_area:
		#print("PROPAGATING INTO LARGE AREA")
		var amount := 16
		for x in range(amount):
			for y in range(amount):
				var new_pos : Vector3 = Vector3.ZERO + Vector3(x - float(amount)/2, 0, y - float(amount)/2) * TILE_SIZE
				if self.global_position == new_pos:
					continue
				
				var new_tile : LegacySnowTile= snow_tile.instantiate()
				new_tile.debug_print = false
				new_tile.debug_propagate_large_area = false
				new_tile.pending_position = new_pos
				get_parent().add_child.call_deferred(new_tile)
			await get_tree().process_frame

		await get_tree().physics_frame
		await get_tree().physics_frame
		await get_tree().physics_frame
		SnowSurfaceManager.announce_all_tiles_ready()
	
## Find the current camera.
func _get_camera_3d() -> Camera3D:
	if !cached_camera:
		cached_camera = get_viewport().get_camera_3d()
	return cached_camera
	
##NOTE: this is distance squared.
func _get_camera_distance() -> float:
	cached_distance_to_cam = _get_camera_3d().global_position.distance_squared_to(global_position)
	return cached_distance_to_cam

## React to viewport size changes.
func _on_size_changed() -> void:
	resfactorready = false
	prepare_LOD_factor()
