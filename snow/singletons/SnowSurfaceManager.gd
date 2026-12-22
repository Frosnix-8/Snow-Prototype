extends Node
## Registers surfaces, resets shared snow, controls storms and queries nearby tiles.
## Public reset heights run from empty to full. The atlas stores the complementary compression.

##Manager of snow surfaces in the game.
#class_name Snow_Surface_Manager
signal all_tiles_ready
var tiles_by_id: Dictionary[int, Snow_Tile] = {}
var Tiles : Array[Snow_Tile]
var snow_mat : ShaderMaterial = preload("../../snow/snow meshes/snow-shader-material.tres")
var blizzard_active : bool = false
var blizzard_accumulation_rate : float = 0.1
enum eventtypes {
	RADIAL, ##Event that has a radius,
	BLIZZARD, ##Event that accumulates every tile.
}
var ticks : int = 0

## Register a tile for spatial queries and network event lookup.
func register_tile(tile : Snow_Tile) -> void:
	Tiles.append(tile)
	tiles_by_id[tile.tile_id] = tile

## Erase the tile from the active list.
func remove_tile(tile : Snow_Tile) -> void:
	Tiles.erase(tile)
	tiles_by_id.erase(tile.tile_id)

func get_tile_by_id(id: int) -> Snow_Tile:
	return tiles_by_id.get(id, null)
##sets to... whatever you choose here. higher is taller snow.
func reset_all_snow(height: float = 1.0) -> void:
	print("resetting snow")
	height = 1.0 - height
	#height = 
	SnowComputeManager._create_atlas(height)
	for x in Tiles:
		x.TMP_CPU_heightmap_reset(height)

## Build the atlas once at load time. No persistent noise texture is needed.
func reset_drifted_snow(noise: FastNoiseLite, height: float, amplitude: float,
		pitch: float = 5.0, strength: float = 0.0, wavelength: float = 2.8, waves: float = 0.0) -> void:
	if amplitude <= 0.0:
		reset_all_snow(height)
		SnowComputeManager.publish_initial_atlas()
		return
	var gpu := SnowComputeManager
	var side := gpu.atlas_resolution
	var compression := 1.0 - height
	var atlas := Image.create_empty(side, side, false, Image.FORMAT_RF)
	atlas.fill(Color(compression, 0, 0))
	for tile in Tiles:
		if tile.has_method("initialize_drifts"):
			tile.initialize_drifts(noise, compression, amplitude, atlas, pitch, strength, wavelength, waves)
		else:
			tile.TMP_CPU_heightmap_reset(compression)
	gpu._create_atlas(compression)
	if gpu.rd.texture_update(gpu.atlas_texture, 0, atlas.get_data()) != OK:
		push_error("Snow upload failed, reverting collision and rendering to uniform snow.")
		reset_all_snow(height)
	gpu.publish_initial_atlas()

## Emit all_tiles_ready.
func announce_all_tiles_ready() -> void:
	all_tiles_ready.emit()

#func _input(event: InputEvent) -> void:
	#if event.is_action_pressed("shinify", true):
		#var n : float = snow_mat.get_shader_parameter("ice_glow_strength")
		#snow_mat.set_shader_parameter("ice_glow_strength", n + 0.1)
	#elif event.is_action_pressed("deshinify", true):
		#var n : float = snow_mat.get_shader_parameter("ice_glow_strength")
		#snow_mat.set_shader_parameter("ice_glow_strength", max(n - 0.1, 0.0))


## Intersect an XZ circle with each surface rectangle using closest points.
func get_tiles_in_radius(world_position: Vector3, radius: float) -> Array[Snow_Tile]:
	var result : Array[Snow_Tile] = []
	#radius *= 1.0 #padding

	for tile : Snow_Tile in Tiles:
		var half_size := tile.surface_half_extents()
		var closest_x : float = clampf(world_position.x, tile.global_position.x - half_size.x, tile.global_position.x + half_size.x)
		var closest_z : float = clampf(world_position.z, tile.global_position.z - half_size.y, tile.global_position.z + half_size.y)
		var dx : float = world_position.x - closest_x
		var dz : float = world_position.z - closest_z
		if (dx * dx + dz * dz) <= radius * radius:
			result.append(tile)
	#print("there are ", result.size(), " tiles around the master.")
	return result

## Toggle at zero, force on above zero or off below zero and return active state.
func debug_toggle_snow_storm(rate: float = 0.1, force: int = 0) -> bool:
	
	if SnowComputeManager.ambient_accumulation_enabled == true and force <= 0:
		deactivate_snow_storm()
		return false
	elif force >= 0:
		activate_snow_storm(rate)
		return true
	return SnowComputeManager.ambient_accumulation_enabled
##begins slowly accumulating snow.
@rpc("authority", "call_remote", "reliable")
func activate_snow_storm(rate: float = 0.1) -> void:
	#print("starting snow blizzard")

	if multiplayer.has_multiplayer_peer() and is_multiplayer_authority():
		activate_snow_storm.rpc(rate)
	
	SnowComputeManager.ambient_accumulation_enabled = true
	blizzard_active = true
	SnowComputeManager.ambient_accumulation_rate = rate
	blizzard_accumulation_rate = rate

## Stop accumulation.
@rpc("authority", "call_remote", "reliable")
func deactivate_snow_storm() -> void:
	#print("stopping snow blizzard")
	blizzard_active = false
	SnowComputeManager.ambient_accumulation_enabled = false
	if multiplayer.has_multiplayer_peer() and is_multiplayer_authority():
		deactivate_snow_storm.rpc()

## Set shared snow shadow quality.
func set_shadow_quality(level : int = 3) -> void:
	Snow_Tile.SHADOW_quality = level
