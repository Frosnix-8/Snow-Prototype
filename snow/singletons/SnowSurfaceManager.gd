extends Node
## The list of every snow surface in play, plus what acts on all of them: resets, starting drifts and snowstorms.
##
## Reset heights run from 0 (bare ground) to 1 (full snow). The atlas and the surfaces store the complement,
## called compression.

const Physics := preload("../scripts/snow_physics.gd")

## Emitted when a map has finished placing its snow.
signal all_tiles_ready
## Every surface in play. A surface adds itself when ready and leaves with the tree.
var surfaces: Array[SnowSurface] = []
## True while snow is falling.
var blizzard_active : bool = false
## Normalized height gained per second during a storm.
var blizzard_accumulation_rate : float = 0.1
## Strength of the icy sheen on untouched snow, from 0 (none) to 1. Every surface shows it, also those added later.
## Only for looks. The game decides when it changes.
var fresh_coat := 0.0:
	set(value):
		if value == fresh_coat:
			return
		fresh_coat = value
		for surface in surfaces:
			surface.show_fresh_coat(value)
## Print each full reset of the snow.
@export var debug_print := false
## Widest stamp in metres that another peer may send. A scoop, the largest one in play, sends 6.
const MAX_REMOTE_STAMP_DIAMETER := 10.0

## True when a stamp received from another peer is safe to apply. Each peer stamps its own scoops
## and kicks at once, so this only stops broken numbers and stamps that would clear a whole field.
func is_remote_stamp_plausible(world_position: Vector3, collision_height: float, diameter: float) -> bool:
	return world_position.is_finite() and is_finite(collision_height) \
		and diameter > 0.0 and diameter <= MAX_REMOTE_STAMP_DIAMETER

## Add a surface to [member surfaces] and give it the current [member fresh_coat].
func register_surface(surface: SnowSurface) -> void:
	surfaces.append(surface)
	surface.show_fresh_coat(fresh_coat)

## Remove a surface from [member surfaces].
func unregister_surface(surface: SnowSurface) -> void:
	surfaces.erase(surface)

## Turn physical snow on or off while the game runs, to compare both. Surfaces added later follow. The project file
## keeps its value.
func set_physical(enabled: bool) -> void:
	ProjectSettings.set_setting(Physics.SETTING, enabled)
	# Headless runs have no GPU.
	SnowComputeManager.physical = enabled and SnowComputeManager.rd != null
	SnowComputeManager.settling.clear()
	SnowComputeManager.waiting_tiles.clear()
	for surface in surfaces:
		surface.physical = enabled

## Swap the values of physical snow on the atlas and in the collision, or go back to normal snow with null. Call it right
## before one of the resets below, never while a match runs: snow that already lies would start to slide by other rules, at
## another moment on every peer. Workers in flight keep the values they started with.
func set_physics_values(values: SnowPhysicsValues = null) -> void:
	Physics.current = SnowPhysicsValues.new() if values == null else values.checked()
	SnowComputeManager.settling.clear()
	SnowComputeManager.waiting_tiles.clear()

## Discard every edit and level all snow at [param height], from 0 (bare ground) to 1 (full snow).
func reset_all_snow(height: float = 1.0) -> void:
	if debug_print:
		print("[SNOW] Resetting all snow to ", height)
	var compression := 1.0 - height
	SnowComputeManager._create_atlas(compression)
	for surface in surfaces:
		surface.reset_collision_heights(compression)

## Start a map from wind drifts. On surfaces with a [member SnowSurface.starting_snow] they lie over that painted snow.
## See [method SnowSurface.initialize_drifts] for the shape parameters.
## Build the atlas once at load time. No persistent noise texture is needed.
func reset_drifted_snow(noise: FastNoiseLite, height: float, amplitude: float,
		pitch: float = 5.0, strength: float = 0.0, wavelength: float = 2.8, waves: float = 0.0) -> void:
	var painted := surfaces.any(func(surface: SnowSurface) -> bool: return not surface.starting_snow.is_empty())
	if amplitude <= 0.0 and not painted:
		reset_all_snow(height)
		SnowComputeManager.publish_initial_atlas()
		return
	var gpu := SnowComputeManager
	var side := gpu.atlas_resolution
	var compression := 1.0 - height
	var atlas := Image.create_empty(side, side, false, Image.FORMAT_RF)
	atlas.fill(Color(compression, 0, 0))
	for surface in surfaces:
		surface.initialize_drifts(noise, compression, amplitude, atlas, pitch, strength, wavelength, waves)
	gpu._create_atlas(compression)
	if gpu.rd.texture_update(gpu.atlas_texture, 0, atlas.get_data()) != OK:
		push_error("Snow upload failed, reverting collision and rendering to uniform snow.")
		reset_all_snow(height)
	gpu.publish_initial_atlas()

## Emit all_tiles_ready.
func announce_all_tiles_ready() -> void:
	all_tiles_ready.emit()

## Every surface that a horizontal circle touches. Unlike stamps, this takes a radius in metres.
func get_surfaces_in_radius(world_position: Vector3, radius: float) -> Array[SnowSurface]:
	var result: Array[SnowSurface] = []
	var point := Vector2(world_position.x, world_position.z)
	for surface in surfaces:
		var center := Vector2(surface.global_position.x, surface.global_position.z)
		# In the directions of the surface, so that a turned one is found where it lies.
		var offset := (point - center).rotated(surface.global_rotation.y)
		var half_size := surface.half_extents()
		if offset.distance_squared_to(offset.clamp(-half_size, half_size)) <= radius * radius:
			result.append(surface)
	return result

## The surfaces out of [param reached] that need a call of their own for an edit of [param diameter] metres. The others
## get the edit from one of these, because they are level with it. Use it to edit surfaces on several floors at once.
func get_separate_surfaces(reached: Array[SnowSurface], world_position: Vector3, diameter: float) -> Array[SnowSurface]:
	var result: Array[SnowSurface] = []
	for surface in reached:
		if not result.any(func(edited: SnowSurface) -> bool: return edited.shares_edit_with(surface, world_position, diameter)):
			result.append(surface)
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
## Start a snowstorm on every peer. [param rate] is the normalized height gained per second.
@rpc("authority", "call_remote", "reliable")
func activate_snow_storm(rate: float = 0.1) -> void:
	#print("starting snow blizzard")

	if multiplayer.has_multiplayer_peer() and is_multiplayer_authority():
		activate_snow_storm.rpc(rate)
	
	SnowComputeManager.ambient_accumulation_enabled = true
	blizzard_active = true
	SnowComputeManager.ambient_accumulation_rate = rate
	blizzard_accumulation_rate = rate

## Stop the snowstorm on every peer.
@rpc("authority", "call_remote", "reliable")
func deactivate_snow_storm() -> void:
	#print("stopping snow blizzard")
	blizzard_active = false
	SnowComputeManager.ambient_accumulation_enabled = false
	if multiplayer.has_multiplayer_peer() and is_multiplayer_authority():
		deactivate_snow_storm.rpc()

## Set shared snow shadow quality.
func set_shadow_quality(level : int = 3) -> void:
	SnowSurface.shadow_quality = level
