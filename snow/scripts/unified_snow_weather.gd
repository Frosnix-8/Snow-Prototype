@tool
@abstract
extends "unified_snow_layout.gd"
## Unified snow, layer 2 of 6. Falling snow and wind drifts.
##
## This layer only computes amounts and shapes. The collision layer applies them.

## Shape of the wind drifts, shared with the tools that prepare snow.
const Drifts = preload("snow_drifts.gd")

## Metres of snowfall that fell since the last time it was handed to the collision.
var pending_snowfall := 0.0

## Add one tick of storm snowfall. The atlas receives the same rate on the GPU.
func _collect_snowfall(delta: float) -> void:
	if SnowSurfaceManager.blizzard_active and not no_collision:
		pending_snowfall += SnowSurfaceManager.blizzard_accumulation_rate * delta * SNOW_MAX_HEIGHT

## Return the snowfall waiting to be applied, in metres, and start counting again from zero.
func _take_snowfall() -> float:
	var amount := pending_snowfall
	pending_snowfall = 0.0
	return amount

## One normalized compression per collision vertex of this field, row by row. The parameters are those of
## [code]snow_drifts.gd[/code], which holds the shape of the drifts.
func _sample_drifts(noise: FastNoiseLite, compression: float, amplitude: float,
		pitch: float, strength: float, wavelength: float, waves: float) -> PackedFloat32Array:
	# Tools also sample fields that are not in the scene yet.
	var origin := global_position if is_inside_tree() else position
	var turn := global_basis.get_euler().y if is_inside_tree() else rotation.y
	return Drifts.sample(noise, origin, metres, spacing, compression, amplitude, pitch, strength, wavelength, waves, turn)

## Paint compression samples into this field's rectangle of the starting atlas. [param grid] is the number of samples
## along X and Z, which may be finer than the collision.
func _draw_drifts(atlas: Image, samples: PackedFloat32Array, grid := cells + Vector2i.ONE) -> void:
	var image := Image.create_from_data(grid.x, grid.y, false, Image.FORMAT_RF, samples.to_byte_array())
	# Grid endpoints are vertices. Crop the extra half-cell at each edge.
	var margin := Vector2i((Vector2(pixels.size) / Vector2(grid - Vector2i.ONE) * 0.5).round())
	var extent := pixels.size + margin * 2
	image.resize(extent.x, extent.y, Image.INTERPOLATE_BILINEAR)
	atlas.blit_rect(image, Rect2i(margin, pixels.size), pixels.position)
