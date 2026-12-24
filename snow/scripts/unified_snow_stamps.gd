@tool
@abstract
extends "unified_snow_collision.gd"
## Unified snow, layer 4 of 6. Every way to edit the snow.
##
## Each edit is one circular stamp, drawn on the visible atlas and queued for the collision with the same numbers.
## [method compress_to_height] is the only one that travels: callers send it with [code].rpc()[/code]. The others are
## run by each peer from events it already knows about, such as footsteps and explosions.

## Width of a footprint in metres.
const FOOTSTEP_DIAMETER := 0.7
## Deepest compression a footprint can reach.
const FOOTSTEP_MAX_DEPTH := 0.4
## Width in metres of the trail left by a moving body.
const TRAIL_DIAMETER := 1.7
## Deepest compression of a normal trail and of a deep one.
const TRAIL_MAX_DEPTH := 0.5
const DEEP_TRAIL_MAX_DEPTH := 0.85
## A trail aims this far above the feet, in metres, because it is wider than the legs that make it.
const TRAIL_CLEARANCE := 0.5
## Matches the strength at which the original tiles refilled their collision.
const ADD_SNOW_STRENGTH := 2.55

#region Edits for gameplay

## Press a footprint down to the sole. See [method SnowSurface.stamp_footstep].
func stamp_footstep(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false) -> void:
	_stamp_contact(world_position, contact_height, 0.0, FOOTSTEP_DIAMETER, FOOTSTEP_MAX_DEPTH, visual_only)

## Press the wider trail of a moving body. See [method SnowSurface.stamp_trail].
func stamp_trail(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false, deep := false) -> void:
	_stamp_contact(world_position, contact_height, TRAIL_CLEARANCE, TRAIL_DIAMETER,
			DEEP_TRAIL_MAX_DEPTH if deep else TRAIL_MAX_DEPTH, visual_only)

## Press snow down to a world-space height. Peers call this through RPC for scoops, kicks and Diggerball paths.
## Stamps from another peer must pass [method SnowSurfaceManager.is_remote_stamp_plausible] first.
@rpc("any_peer", "call_local", "reliable")
func compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH,
		displaced := Physics.DISPLACED_SHARE) -> void:
	if multiplayer.get_remote_sender_id() != 0 and not SnowSurfaceManager.is_remote_stamp_plausible(world_position, height, diameter):
		return
	_compress_to_height(world_position, height, diameter, mode, 1.0, displaced)

## Press snow down to a normalized depth. The visible snow and the collision receive the same stamp.
## [param displaced] is the share of the removed snow that piles up around it.
func compress_by_depth(world_position: Vector3, depth: float, diameter: float, mode := StampMode.BOTH,
		displaced := Physics.DISPLACED_SHARE) -> void:
	# This can come from another peer. NaN fails the comparison and counts as nothing.
	displaced = minf(displaced, Physics.MAX_SHARE) if displaced > 0.0 else 0.0
	var uv := world_to_surface_uv(world_position)
	if mode != StampMode.COLLISION:
		stamp_visual(uv, diameter, depth, false, displaced)
	if mode != StampMode.VISUAL:
		queue_collision_stamp(uv, diameter, depth, false, displaced)

## Blast a crater. A normalized depth is measured down from [param world_position] and also caps the compression.
## Each peer digs its own copy of the crater, so this never applies the limits meant for stamps sent by others.
func dig_crater(world_position: Vector3, diameter: float, depth: float, depth_is_height := false) -> void:
	if depth_is_height:
		_compress_to_height(world_position, depth, diameter, StampMode.BOTH, 1.0, Physics.CRATER_SHARE)
	elif depth > 0.0:
		_compress_to_height(world_position, world_position.y - depth * SNOW_MAX_HEIGHT, diameter, StampMode.BOTH, minf(depth, 1.0), Physics.CRATER_SHARE)

## Raise the snow for one physics tick, on the atlas and in the collision.
func add_snow(world_position: Vector3, diameter: float, rate := 0.005, visual_only := false) -> void:
	var amount := maxf(0.0, rate * get_physics_process_delta_time() * ADD_SNOW_STRENGTH)
	var uv := world_to_surface_uv(world_position)
	stamp_visual(uv, diameter, amount, true)
	if not visual_only:
		queue_collision_stamp(uv, diameter, amount, true)

#endregion
#region Shared steps

## Draw one circular stamp on the visible atlas only, clipped to this field's rectangle.
func stamp_visual(local_uv: Vector2, diameter: float, depth: float, add := false, displaced := 0.0) -> void:
	if allocation_failed:
		return
	SnowComputeManager.request_region_stamp(local_to_atlas_uv(local_uv), region.size * (0.5 * diameter) / metres, depth, int(add), pixels,
			0.5 * diameter if physical else 0.0, displaced)

## Stamp under a foot or body. Without a contact height, press straight to the depth limit.
func _stamp_contact(world_position: Vector3, contact_height: float, clearance: float, diameter: float, max_depth: float, visual_only: bool) -> void:
	var mode := StampMode.VISUAL if visual_only else StampMode.BOTH
	if contact_height == NO_CONTACT_HEIGHT:
		compress_by_depth(world_position, max_depth, diameter, mode)
	else:
		_compress_to_height(world_position, contact_height + clearance, diameter, mode, max_depth)

## Turn a world-space height into a depth below full snow, then stamp it. Heights above the snow do nothing.
func _compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH, max_depth := 1.0,
		displaced := Physics.DISPLACED_SHARE) -> void:
	var local_height := to_local(Vector3(world_position.x, height, world_position.z)).y
	var depth := clampf(1.0 - local_height / SNOW_MAX_HEIGHT, 0.0, max_depth)
	if depth > 0.0:
		compress_by_depth(world_position, depth, diameter, mode, displaced)

#endregion
