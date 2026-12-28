@abstract
class_name SnowSurface
extends StaticBody3D
## The contract every piece of deformable snow follows. Game code only needs this class.
##
## Two implementations exist. [code]unified_snow.gd[/code] is the rectangular field used by every current
## map. [LegacySnowTile] is the older fixed 6 m tile.[br]
## [br]
## [b]Vocabulary.[/b] To [i]compress[/i] lowers snow and to [i]add[/i] raises it. A [i]stamp[/i] is one circular edit.
## Stamps are sized by [i]diameter[/i] in metres. Depths are normalized: 0 leaves full snow and 1 reaches the ground.
## Heights are world-space Y in metres unless a name says local.

## What a stamp changes. Values are sent through RPCs, so keep their order.
enum StampMode {
	BOTH, ## The visible snow and the collision.
	VISUAL, ## Only the visible snow.
	COLLISION, ## Only the collision that players walk on.
}

## Rules for how displaced snow moves.
const Physics = preload("snow_physics.gd")
## Height of untouched, full snow above the surface origin, in metres. Saved snow maps count in the same height.
const SNOW_MAX_HEIGHT := SnowMap.MAX_HEIGHT_M
## Edge of a legacy tile in metres. Detail textures and mesh density are still expressed per tile.
const TILE_SIZE := 6.0
## Pass this as a contact height to press the stamp to its own depth limit.
const NO_CONTACT_HEIGHT := -999.0

## Coarseness level from which patches stop casting shadows. Set by the graphics menu.
static var shadow_quality := 3
## Mesh density from 0 to 2. It never affects the atlas or the collision grid. Set by the graphics menu.
static var mesh_quality := 2
## How the snow is drawn, see [member surface_detail]. The values match the order of the graphics menu.
enum SurfaceDetail {
	## The smooth surface with one finer ring of vertices around the camera, for rounder outlines up close.
	FINE,
	## Heights and slopes rebuilt between the texels of the atlas, shaded for every pixel.
	SMOOTH,
	## Plain bilinear heights with normals per vertex. The cheapest, but stamps show single texels.
	CLASSIC,
}
## Set by the graphics menu. Optimized fields follow it within a few physics ticks. Never affects the atlas or collision.
static var surface_detail := SurfaceDetail.FINE
## Draw the smooth surface with half the vertices of FINE and simpler averages for crystals and glow. FINE and SMOOTH then
## look the same. The graphics menu sets it from Experimental Optimizations, because outlines become coarser. CLASSIC
## ignores it.
static var reduced_detail := false
## False presses footprints into the collision with the round stamp again, so their depth depends on where they fall.
## Experimental, kept for comparison. See [method press_footprint].
static var even_footprints := true

@export_category("Start")
## File of the painted snow, a [SnowMap], that a match starts with. The random wind drifts of the match lie over it, as
## strong as [member SnowMap.weathering] says. A path rather than a resource, so a missing or damaged file cannot stop the
## map from loading. Legacy tiles ignore it.
@export_file("*.res") var starting_snow := ""
@export_category("Debug")
## Print mesh density and update messages for this surface.
@export var debug_print := false
@export_category("Collision")
## Skip collision entirely. The snow stays visible and stampable.
@export var no_collision := false
## Evaluate collision edits on worker threads.
@export var use_thread := true
## Physics ticks between two batches of collision edits.
@export var collision_update_ratio := 4
@export_category("Transform")
## Rise in metres per metre along local X. The field stays upright: its ground slopes, while depths still count straight
## up and nothing moves as seen from above. 0 is level ground. Experimental on unified fields, whose snow then has half as
## many lines. Set it before the field enters the scene.
@export var x_axis_shear := 0.0
## Rise in metres per metre along local Z. See [member x_axis_shear].
@export var z_axis_shear := 0.0

## Editor preview and, on legacy tiles, the rendered mesh.
@onready var snow_mesh: MeshInstance3D = $SnowMesh
## Collision node of the legacy tile. Unified fields disable it and build their own chunks.
@onready var height_collision: CollisionShape3D = $HeightCollision


## Remove this surface from shared tracking.
func _exit_tree() -> void:
	SnowSurfaceManager.unregister_surface(self)


#region Editing snow

## Press a foot-sized print, 0.7 m wide. [param contact_height] is the world height of the sole.
@abstract func stamp_footstep(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false) -> void

## Press the 1.7 m wide trail of a moving body. [param deep] raises the depth limit, used for crouching.
@abstract func stamp_trail(world_position: Vector3, contact_height := NO_CONTACT_HEIGHT, visual_only := false, deep := false) -> void

## Press snow down until its surface meets [param height], a world-space Y. Snow already lower is untouched.
## [param displaced] is the share of the removed snow that piles up around the stamp. Leave it out for the share of the
## snow in play, and pass 0 when the snow is taken away.
@abstract func compress_to_height(world_position: Vector3, height: float, diameter: float, mode := StampMode.BOTH, displaced := Physics.SNOW_SHARE) -> void

## Press one piece of a path that is dug in many overlapping stamps, like the tunnel of a Diggerball. The same as
## [method compress_to_height], but physical snow beside the path starts to slide only once the digging has paused.
func dig_path(world_position: Vector3, height: float, diameter: float) -> void:
	compress_to_height(world_position, height, diameter)

## Press the print of a foot down to its sole, whose world height is [param sole_height]. The same as
## [method compress_to_height], but the collision gets the same depth wherever the foot comes down.
func press_footprint(world_position: Vector3, sole_height: float, diameter: float) -> void:
	compress_to_height(world_position, sole_height, diameter)

## Press snow down to a normalized depth, whatever the height of [param world_position].
@abstract func compress_by_depth(world_position: Vector3, depth: float, diameter: float, mode := StampMode.BOTH, displaced := Physics.SNOW_SHARE) -> void

## Blast a crater. [param depth] is normalized, or the world-space Y of the crater floor with [param depth_is_height].
## [param raised] is for a crater that comes late: metres of snow from [method add_snow] that should lie on its floor, but
## came down before it here. The crater leaves that much. A negative value digs deeper, for a crater that comes early.
@abstract func dig_crater(world_position: Vector3, diameter: float, depth: float, depth_is_height := false, raised := 0.0) -> void

## Raise snow for one physics tick. [param rate] is per second, so callers repeat this or pass a large rate once.
@abstract func add_snow(world_position: Vector3, diameter: float, rate := 0.005, visual_only := false) -> void

## Metres that [method add_snow] raises the snow in [param seconds], [param distance] metres from the middle of a circle of
## [param diameter] metres. Snow that reaches its full height gains less. Zero on a surface that does not support the
## [code]raised[/code] of [method dig_crater].
func added_height(_rate: float, _seconds: float, _distance: float, _diameter: float) -> float:
	return 0.0

## Whether an edit of this surface, a circle of [param diameter] metres around a place, also reaches [param _other]. Then
## [param _other] must not get a call of its own. Unified fields share edits with level neighbours, see
## [code]unified_snow_stamps.gd[/code]. Other snow never does.
func shares_edit_with(_other: SnowSurface, _world_position: Vector3, _diameter: float) -> bool:
	return false

#endregion
#region Collision state

## Discard every edit and set one flat compression, from 0 (full snow) to 1 (bare ground).
@abstract func reset_collision_heights(compression: float) -> void

## Apply every queued edit to the collision now. This can stall the frame, so gameplay should not need it.
@abstract func publish_collision_now() -> void

## True while an edit is waiting to reach the collision.
@abstract func has_pending_edits() -> bool

## Shape the snow into wind drifts. Surfaces without drift support fall back to flat snow.
## See the unified implementation for the parameters.
func initialize_drifts(_noise: FastNoiseLite, compression: float, _amplitude: float, _atlas: Image,
		_pitch := 5.0, _strength := 0.0, _wavelength := 2.8, _waves := 0.0) -> void:
	reset_collision_heights(compression)

## Ask for the collision around a point to be refreshed first. A hint, never a guarantee.
func prioritize_scoop(_world_point: Vector3) -> void:
	pass

#endregion
#region Appearance

## Show the icy sheen of untouched snow with this strength, from 0 to 1. Set [member SnowSurfaceManager.fresh_coat]
## instead of calling this. Surfaces without the sheen ignore it.
func show_fresh_coat(_strength: float) -> void:
	pass

#endregion
#region Shape and coordinates

## Half the horizontal size in metres, for radius queries.
@abstract func half_extents() -> Vector2

## Convert a world position to 0–1 coordinates across this surface.
@abstract func world_to_surface_uv(world_position: Vector3) -> Vector2

## Whether the ground of this surface slopes.
func is_sloped() -> bool:
	return x_axis_shear != 0.0 or z_axis_shear != 0.0

## Height in metres of the sloped ground above the surface origin at a local place. 0 everywhere on level ground.
func ground_rise(x: float, z: float) -> float:
	return x_axis_shear * x + z_axis_shear * z

## Convert a world position to the coordinates of the snow: X and Z are local to the surface, and Y is the height in
## metres above its ground, which may slope. Use this instead of [method Node3D.to_local] wherever a height matters.
func to_snow(world_position: Vector3) -> Vector3:
	var place := to_local(world_position)
	place.y -= ground_rise(place.x, place.z)
	return place

## The reverse of [method to_snow].
func from_snow(place: Vector3) -> Vector3:
	return to_global(Vector3(place.x, place.y + ground_rise(place.x, place.z), place.z))

## Convert 0–1 surface coordinates to coordinates in the shared snow atlas.
@abstract func local_to_atlas_uv(local_uv: Vector2) -> Vector2

## Refresh the mesh partition for the current camera.
@abstract func update_level_of_detail() -> void

## Height of a sheared surface at [param location].
func shear_height_offset(location: Vector3) -> float:
	return location.y + (x_axis_shear * location.x) + (z_axis_shear * location.z)

#endregion
