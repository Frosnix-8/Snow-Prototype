extends RefCounted
## Rules for how pressed snow moves. The atlas shaders and the collision workers both read these numbers.
##
## An edit goes through three steps:[br]
## 1. [b]Press.[/b] A stamp lowers the snow, as it always did.[br]
## 2. [b]Pile up.[/b] A share of the removed volume lands in a rim just outside the pressed area. The rest is
## compacted and lost.[br]
## 3. [b]Settle.[/b] Snow steeper than it can hold slides down for a moment. Narrow walls hold far less than broad
## banks, so they collapse. Sliding compacts the snow a little more.[br]
## Volume therefore never grows, except through [method SnowSurface.add_snow] and snowfall.[br]
## Slopes are metres of height per metre of ground. All other lengths are metres.

## Project setting that turns steps 2 and 3 off. Every peer must use the same value.
const SETTING := "snow/physical_snow"

## Share of the removed volume that piles up around feet, bodies, kicks and Diggerballs.
const DISPLACED_SHARE := 0.45
## Explosions throw more of the snow away.
const CRATER_SHARE := 0.3
## Upper limit for any share, so that repeated stamps in one place always run out.
const MAX_SHARE := 0.6
## Width of a rim relative to the radius of the pressed area, and its limits.
const RIM_WIDTH := 0.45
const RIM_MIN_WIDTH := 0.2
## Large craters keep a distinct lip instead of a wide, flat one.
const RIM_MAX_WIDTH := 1.5

## Steepest slope a broad bank can hold, about 60 degrees.
const STABLE_SLOPE := 1.7
## Steepest slope the sides of a narrow wall can hold, about 27 degrees.
const NARROW_SLOPE := 0.5
## A wall is narrow when the snow falls away steeply on both sides of its crest, within about a metre. Every point
## looks along four lines for the highest snow around it, then takes the gentler of the two slopes leading down from
## there. The whole face of the wall is weakened together, so it slides instead of only losing its tip.
## That slope is compared with these: where a wall starts to weaken, and where it is fully weak.
const NARROW_START := 0.3
const NARROW_FULL := 0.6
## Distance between the points examined along a line, and how many there are on each side. The
## settling shader always uses four.
const NARROW_REACH := 0.25
const NARROW_POINTS := 4
## Share of the excess height exchanged with each of the eight neighbours per step. Above 0.125 it can overshoot.
const FLOW := 0.125
## Share of the sliding snow that survives the slide.
const SLIDE_KEEP := 0.85
## Longest time in seconds that the atlas settles after the last edit nearby. It stops earlier where nothing moves.
const SETTLE_SECONDS := 3.0
## Seconds without a new stamp of a path after which its walls start to slide. The stamps of a path reach each peer spread
## over other ticks. Walls that slid between two of them would end up different on every screen.
const PATH_PAUSE_S := 0.5

## True when the project uses physical snow. Read once by each user at startup.
static func is_enabled() -> bool:
	return ProjectSettings.get_setting(SETTING, true)

## Width of the rim around a pressed area of the given radius.
static func rim_width(radius: float) -> float:
	return clampf(RIM_WIDTH * radius, RIM_MIN_WIDTH, RIM_MAX_WIDTH)
