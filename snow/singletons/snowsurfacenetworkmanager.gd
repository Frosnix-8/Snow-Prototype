extends Node
## Sends the stamps of legacy tiles to the other peers in small batches.
##
## Only [LegacySnowTile] uses this. Unified snow sends [code]compress_to_height[/code] directly through RPC, and
## each peer replays the footsteps and craters it already knows about.

## Which editing function to replay. Values travel between peers, so keep their order.
enum SnowEvent {
	TRAIL, ## [code]stamp_trail[/code]. A positive diameter marks a deep trail.
	STEP, ## [code]stamp_footstep[/code].
	CRATER, ## [code]dig_crater[/code] with a normalized depth.
	COMPRESSION, ## [code]compress_by_depth[/code].
	ADD, ## [code]add_snow[/code]. The depth field carries the rate.
}
## Order of the fields in one queued event.
enum Field { TILE_ID, EVENT, POSITION, DEPTH, DIAMETER }

## Physics ticks between two batches.
const SEND_INTERVAL := 4

## Legacy tiles by the ID they share on every peer. Tiles add and remove themselves.
var tiles_by_id: Dictionary[int, LegacySnowTile] = {}
## Events waiting for the next batch.
var pending_events: Array[Array] = []
var ticks := 0

func _physics_process(_delta: float) -> void:
	ticks += 1
	if ticks % SEND_INTERVAL == 0:
		_send_events()

## Queue one stamp for the other peers. Does nothing offline.
## [param depth_or_height] is whatever the matching editing function takes in that position.
func queue_event(tile: LegacySnowTile, event: SnowEvent, world_position: Vector3, depth_or_height: float, diameter: float) -> void:
	if not multiplayer.has_multiplayer_peer() or multiplayer.multiplayer_peer is OfflineMultiplayerPeer:
		return
	pending_events.append([tile.tile_id, event, world_position, depth_or_height, diameter])

## Send the waiting batch.
func _send_events() -> void:
	if pending_events.is_empty():
		return
	_receive_events.rpc(pending_events)
	pending_events.clear()

## Replay the stamps of another peer without relaying them again.
@rpc("any_peer", "call_remote", "reliable")
func _receive_events(events: Array[Array]) -> void:
	var missed := 0
	for event in events:
		var tile: LegacySnowTile = tiles_by_id.get(event[Field.TILE_ID])
		if tile == null:
			missed += 1
			continue
		var where: Vector3 = event[Field.POSITION]
		var depth: float = event[Field.DEPTH]
		var diameter: float = event[Field.DIAMETER]
		match event[Field.EVENT]:
			SnowEvent.TRAIL: tile.stamp_trail(where, depth, false, diameter > 0.0, true)
			SnowEvent.STEP: tile.stamp_footstep(where, depth, false, true)
			SnowEvent.CRATER: tile.dig_crater(where, diameter, depth, false, 0.0, true)
			SnowEvent.COMPRESSION: tile.compress_by_depth(where, depth, diameter, SnowSurface.StampMode.BOTH, 0.0, false, true)
			SnowEvent.ADD: tile.add_snow(where, diameter, depth, false, true)
	if missed > 0:
		push_warning("dropped %d snow events, tile_id not found on this peer" % missed)
