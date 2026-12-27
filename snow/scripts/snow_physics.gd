@tool
extends RefCounted
## Rules for how pressed snow moves. The atlas shaders and the collision workers both follow them.
##
## The numbers that make one snow different from another are in [SnowPhysicsValues]. The rest is fixed here.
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

## The values of the snow in play. Use [method SnowSurfaceManager.set_physics_values] to swap them, never write here.
## Workers get this object with their work, so nobody may change it. A swap replaces it.
static var current := SnowPhysicsValues.new()

## Stands for [member SnowPhysicsValues.displaced_share] of the snow in play, wherever a stamp takes a share. Every peer
## looks it up itself. Any other negative share counts as 0.
const SNOW_SHARE := -1.0
## Upper limit for any share, so that repeated stamps in one place always run out.
const MAX_SHARE := 0.6

## A wall is narrow when the snow falls away steeply on both sides of its crest, within about a metre. Every point
## looks along four lines for the highest snow around it, then takes the gentler of the two slopes leading down from
## there. The whole face of the wall is weakened together, so it slides instead of only losing its tip.
## That slope is compared with [member SnowPhysicsValues.narrow_start] and [member SnowPhysicsValues.narrow_full].
## These are the distance between the points examined along a line, and how many there are on each side. The
## settling shader always uses four.
const NARROW_REACH := 0.25
const NARROW_POINTS := 4
## Longest time in seconds that the atlas settles after the last edit nearby. It stops earlier where nothing moves. The
## collision has no such limit, so a shorter time would let the two drift apart.
const SETTLE_SECONDS := 3.0
## Seconds without a new stamp of a path after which its walls start to slide. The stamps of a path reach each peer spread
## over other ticks. Walls that slid between two of them would end up different on every screen.
const PATH_PAUSE_S := 0.5

## True when the project uses physical snow. Read once by each user at startup.
static func is_enabled() -> bool:
	return ProjectSettings.get_setting(SETTING, true)

## The share that a stamp really uses, from 0 to [constant MAX_SHARE]. [param asked] can come from another peer. NaN fails
## the comparison and counts as nothing.
static func usable_share(asked: float) -> float:
	if asked == SNOW_SHARE:
		asked = current.displaced_share
	return minf(asked, MAX_SHARE) if asked > 0.0 else 0.0
