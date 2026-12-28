@tool
@abstract
extends "unified_snow_collision.gd"
## Unified snow, layer 4 of 6. Every way to edit the snow.
##
## Each edit is one circular stamp, drawn on the visible atlas and queued for the collision with the same numbers.
## Only [method compress_to_height] and [method dig_path] travel: callers send them with [code].rpc()[/code]. The others are
## run by each peer from events it already knows about, such as footsteps and explosions.[br]
## Fields that lie side by side at the same height act as one: [method _spread_stamp] gives an edit of one of them to
## every other one that the circle touches. Callers therefore edit one field only.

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
## Fields whose ground differs by at most this many metres under a stamp count as level, and share it. SnowRoller joins
## the snow of fields by the same value, LEVEL_M in SnowRoller/core/snow_joins.gd.
const LEVEL_M := 0.02

#region Edits for gameplay

## Press a footprint down to the sole. See [method SnowSurface.stamp_footstep].
func stamp_footstep(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false) -> void:
	_stamp_contact(world_position, contact_height, 0.0, FOOTSTEP_DIAMETER, FOOTSTEP_MAX_DEPTH, visual_only)

## Press the wider trail of a moving body. See [method SnowSurface.stamp_trail].
func stamp_trail(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false, deep := false) -> void:
	_stamp_contact(world_position, contact_height, TRAIL_CLEARANCE, TRAIL_DIAMETER,
			DEEP_TRAIL_MAX_DEPTH if deep else TRAIL_MAX_DEPTH, visual_only)

## Press snow down to a world-space height. Peers call this through RPC for scoops and kicks.
## Stamps from another peer must pass [method SnowSurfaceManager.is_remote_stamp_plausible] first.
@rpc("any_peer", "call_local", "reliable")
func compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH,
		displaced := Physics.SNOW_SHARE) -> void:
	if multiplayer.get_remote_sender_id() != 0 and not SnowSurfaceManager.is_remote_stamp_plausible(world_position, height, diameter):
		return
	_compress_to_height(world_position, height, diameter, mode, 1.0, displaced)

## Press one piece of a path. Its walls wait for [constant Physics.PATH_PAUSE_S] without another piece on this field, then
## all of them slide together. So they come to rest alike on every peer, however the pieces were spread on their way.
@rpc("any_peer", "call_local", "reliable")
func dig_path(world_position: Vector3, height: float, diameter: float) -> void:
	if multiplayer.get_remote_sender_id() != 0 and not SnowSurfaceManager.is_remote_stamp_plausible(world_position, height, diameter):
		return
	_compress_to_height(world_position, height, diameter, StampMode.BOTH, 1.0, Physics.SNOW_SHARE, 0.0, true)

## Press the print of a foot. See [method SnowSurface.press_footprint]. The visible snow gets the usual round stamp.
func press_footprint(world_position: Vector3, sole_height: float, diameter: float) -> void:
	_compress_to_height(world_position, sole_height, diameter, StampMode.BOTH, 1.0, Physics.SNOW_SHARE, 0.0, false, SnowSurface.even_footprints)

## Press snow down to a normalized depth. The visible snow and the collision receive the same stamp.
## [param displaced] is the share of the removed snow that piles up around it. [param lift] raises the floor of the stamp
## by a normalized height, see [method dig_crater]. [param waits] is for paths, see [method dig_path].
## [param footprint] is for feet, see [method press_footprint].
func compress_by_depth(world_position: Vector3, depth: float, diameter: float, mode := StampMode.BOTH,
		displaced := Physics.SNOW_SHARE, lift := 0.0, waits := false, footprint := false) -> void:
	_spread_stamp(world_position, diameter, depth, mode, false, Physics.usable_share(displaced), lift, waits, footprint)

## Blast a crater. A normalized depth is measured down from [param world_position] and also caps the compression.
## Each peer digs its own copy of the crater, so this never applies the limits meant for stamps sent by others.
## [param raised] is in metres and lifts the whole floor of the crater, also where it reaches the ground.
func dig_crater(world_position: Vector3, diameter: float, depth: float, depth_is_height := false, raised := 0.0) -> void:
	var lift := raised / SNOW_MAX_HEIGHT
	if depth_is_height:
		_compress_to_height(world_position, depth, diameter, StampMode.BOTH, 1.0, Physics.current.crater_share, lift)
	elif depth > 0.0:
		_compress_to_height(world_position, world_position.y - depth * SNOW_MAX_HEIGHT, diameter, StampMode.BOTH, minf(depth, 1.0), Physics.current.crater_share, lift)

## Raise the snow for one physics tick, on the atlas and in the collision.
func add_snow(world_position: Vector3, diameter: float, rate := 0.005, visual_only := false) -> void:
	var amount := maxf(0.0, rate * get_physics_process_delta_time() * ADD_SNOW_STRENGTH)
	_spread_stamp(world_position, diameter, amount, StampMode.VISUAL if visual_only else StampMode.BOTH, true, 0.0, 0.0)

## Metres that [method add_snow] raises the snow in [param seconds] at a place. It has the profile of the stamp.
func added_height(rate: float, seconds: float, distance: float, diameter: float) -> float:
	return maxf(0.0, rate * seconds * ADD_SNOW_STRENGTH) * SNOW_MAX_HEIGHT * smoothstep(0.0, 1.0, 1.0 - distance / (diameter * 0.5))

#endregion
#region Stamps across fields
# ============ MAIN: give one stamp to every field it touches ============

## Stamp this field, and every other field that is level with it and lies under the circle. Each gets the same circle
## and cuts off what lies outside of it, so the snow of fields that overlap a little stays equal where they do. The rim
## of physical snow does not double, because every field piles up only what it lost itself.[br]
## Fields are stamped through [method _stamp_here], which never spreads.
func _spread_stamp(world_position: Vector3, diameter: float, depth: float, mode: StampMode, add: bool, displaced: float, lift: float,
		waits := false, footprint := false) -> void:
	_stamp_here(world_position, diameter, depth, mode, add, displaced, lift, waits, footprint)
	if SnowSurfaceManager.surfaces.size() < 2:
		return
	for other in SnowSurfaceManager.surfaces:
		if shares_edit_with(other, world_position, diameter):
			other._stamp_here(world_position, diameter, depth, mode, add, displaced, lift, waits, footprint)

## Whether [method _spread_stamp] hands an edit of this field on to [param other]. The place may lie outside this field.
func shares_edit_with(other: SnowSurface, world_position: Vector3, diameter: float) -> bool:
	return other != self and other.get_script() == get_script() and other._is_touched_by(world_position, diameter * 0.5) \
			and absf(other._ground_height(world_position) - _ground_height(world_position)) <= LEVEL_M

## Stamp this field alone, on the atlas and in the collision with the same numbers.
func _stamp_here(world_position: Vector3, diameter: float, depth: float, mode: StampMode, add: bool, displaced: float, lift: float,
		waits := false, footprint := false) -> void:
	var uv := world_to_surface_uv(world_position)
	if mode != StampMode.COLLISION:
		stamp_visual(uv, diameter, depth, add, displaced, lift, waits)
	if mode != StampMode.VISUAL:
		queue_collision_stamp(uv, diameter, depth, add, displaced, lift, waits, footprint)

## World height in metres of the plane that this field lies on, straight above or below a place. Fields are compared by
## this and not by their positions, which say nothing about a tilted field.
func _ground_height(world_position: Vector3) -> float:
	var up := global_basis.z.cross(global_basis.x)
	var way := world_position - global_position
	var level := global_position.y - (up.x * way.x + up.z * way.z) / up.y
	if not is_sloped():
		return level
	var place := to_local(world_position)
	return level + ground_rise(place.x, place.z)

## True when a circle of [param radius] metres around a place reaches this field.
func _is_touched_by(world_position: Vector3, radius: float) -> bool:
	var from_middle := (world_to_surface_uv(world_position) - Vector2.ONE * 0.5) * metres
	return from_middle.distance_squared_to(from_middle.clamp(-half_extents(), half_extents())) <= radius * radius

#endregion
#region Shared steps

## Draw one circular stamp on the visible atlas only, clipped to this field's rectangle.
func stamp_visual(local_uv: Vector2, diameter: float, depth: float, add := false, displaced := 0.0, lift := 0.0,
		waits := false) -> void:
	if allocation_failed:
		return
	SnowComputeManager.request_region_stamp(local_to_atlas_uv(local_uv), region.size * (0.5 * diameter) / metres, depth, int(add), pixels,
			0.5 * diameter if physical else 0.0, displaced, lift, waits)

## Stamp under a foot or body. Without a contact height, press straight to the depth limit.
func _stamp_contact(world_position: Vector3, contact_height: float, clearance: float, diameter: float, max_depth: float, visual_only: bool) -> void:
	var mode := StampMode.VISUAL if visual_only else StampMode.BOTH
	if contact_height == NO_CONTACT_HEIGHT:
		compress_by_depth(world_position, max_depth, diameter, mode)
	else:
		_compress_to_height(world_position, contact_height + clearance, diameter, mode, max_depth)

## Turn a world-space height into a depth below full snow, then stamp it. Heights above the snow do nothing.
func _compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH, max_depth := 1.0,
		displaced := Physics.SNOW_SHARE, lift := 0.0, waits := false, footprint := false) -> void:
	var local_height := to_snow(Vector3(world_position.x, height, world_position.z)).y
	var depth := clampf(1.0 - local_height / SNOW_MAX_HEIGHT, 0.0, max_depth)
	if depth > 0.0:
		compress_by_depth(world_position, depth, diameter, mode, displaced, lift, waits, footprint)

#endregion
