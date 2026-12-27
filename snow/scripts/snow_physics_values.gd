@tool
class_name SnowPhysicsValues
extends Resource
## One set of values for physical snow. The defaults are normal snow.
##
## Hand a set to [method SnowSurfaceManager.set_physics_values] right before fresh snow is laid. The atlas shaders and the
## collision workers then use the same numbers. What each step does is described in snow_physics.gd.[br]
## Slopes are metres of height per metre of ground. All other lengths are metres.

@export_group("Pile up")
## Share of the removed snow that piles up around feet, bodies, kicks and Diggerballs. The rest is packed and lost.
@export_range(0.0, 0.6, 0.01) var displaced_share := 0.45
## The same share for explosions and hard landings. They throw more of the snow away.
@export_range(0.0, 0.6, 0.01) var crater_share := 0.3
## Width of a rim relative to the radius of the pressed area. A wider rim holds the same snow and is lower.
@export_range(0.1, 1.0, 0.01) var rim_width := 0.45
## Narrowest rim.
@export_range(0.1, 1.0, 0.01, "suffix:m") var rim_min_width := 0.2
## Widest rim. Large craters keep a distinct lip instead of a wide, flat one.
@export_range(0.2, 3.0, 0.05, "suffix:m") var rim_max_width := 1.5

@export_group("Hold")
## Steepest slope a broad bank can hold. 1.7 is about 60 degrees.
@export_range(0.3, 4.0, 0.05) var stable_slope := 1.7
## Steepest slope the sides of a narrow wall can hold. 0.5 is about 27 degrees. Snow flatter than this is never examined,
## so a low value costs time.
@export_range(0.2, 2.0, 0.05) var narrow_slope := 0.5
## A wall starts to weaken where the snow falls away this steeply on both sides of its crest. Lower values also weaken
## wider walls.
@export_range(0.05, 3.0, 0.05) var narrow_start := 0.3
## A wall is fully weak where the snow falls away this steeply on both sides.
@export_range(0.1, 4.0, 0.05) var narrow_full := 0.6

@export_group("Slide")
## Share of the excess height that slides to each of the eight neighbours per step. Lower values slide slower. Above 0.125
## it could overshoot.
@export_range(0.02, 0.125, 0.005) var flow := 0.125
## Share of the sliding snow that survives the slide. The rest is packed. Low values let a slide run out early.
@export_range(0.0, 1.0, 0.01) var slide_keep := 0.85

## A copy that keeps the rules of physical snow whatever was typed in: volume never grows, sliding never overshoots, and
## the narrow slope is the lowest one. Nobody may change it afterwards, because workers read it.
func checked() -> SnowPhysicsValues:
	const Physics := preload("snow_physics.gd")
	var copy := SnowPhysicsValues.new()
	copy.displaced_share = clampf(displaced_share, 0.0, Physics.MAX_SHARE)
	copy.crater_share = clampf(crater_share, 0.0, Physics.MAX_SHARE)
	copy.rim_width = maxf(rim_width, 0.01)
	copy.rim_min_width = maxf(rim_min_width, 0.05)
	copy.rim_max_width = maxf(rim_max_width, copy.rim_min_width)
	copy.stable_slope = maxf(stable_slope, 0.2)
	copy.narrow_slope = clampf(narrow_slope, 0.2, copy.stable_slope)
	copy.narrow_start = maxf(narrow_start, 0.0)
	copy.narrow_full = maxf(narrow_full, copy.narrow_start + 0.01)
	copy.flow = clampf(flow, 0.0, 0.125)
	copy.slide_keep = clampf(slide_keep, 0.0, 1.0)
	return copy

## Width of the rim around a pressed area of the given radius.
func rim_width_around(radius: float) -> float:
	return clampf(rim_width * radius, rim_min_width, rim_max_width)
