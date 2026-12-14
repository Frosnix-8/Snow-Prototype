extends Node3D
## Run in a debug build with the snow autoloads at either atlas resolution.

## Surface factory for one scene-wide allocation batch.
func _surface(parent: Node, size: Vector2, density: float, protect := false) -> Variant:
	var body = preload("../scenes/unified_snow.tscn").instantiate()
	body.metres = size
	body.texels_per_metre = density
	body.protect_density = protect
	body.no_collision = true
	body.levels = 0
	parent.add_child(body)
	return body

## Validate literal density, protected overflow, late arrivals and impossible layouts.
func _ready() -> void:
	var side := SnowComputeManager.atlas_resolution
	var scene := Node3D.new()
	var a = _surface(scene, Vector2(8, 4), 128)
	var b = _surface(scene, Vector2(4, 4), 128)
	var main = _surface(scene, Vector2(16, 16), (side - 256) / 16.0, true)
	var raised = _surface(scene, Vector2(2, 4), 64, true)
	add_child(scene)
	assert(main.pixels == Rect2i(0, 0, side - 256, side - 256))
	assert(raised.pixels.size == Vector2i(128, 256))
	assert(a.effective_density == Vector2(64, 64))
	assert(b.effective_density == a.effective_density)
	var previous: Rect2i = a.pixels
	var late = _surface(scene, Vector2(1, 2), 32)
	assert(late.pixels.size == Vector2i(32, 64) and a.pixels == previous)
	for body in scene.get_children():
		assert(SnowSurfaceManager.Tiles.has(body))
		assert(Rect2i(0, 0, side, side).encloses(body.pixels))
		for other in scene.get_children():
			assert(other == body or not body.pixels.intersects(other.pixels))
	scene.free()
	var invalid := Node3D.new()
	_surface(invalid, Vector2(16, 16), 129, true)
	assert(preload("snow_atlas_layout.gd").plan(invalid.get_children(), 2048).is_empty())
	invalid.free()
	print("Snow layout checks passed at ", side)
	get_tree().quit()
