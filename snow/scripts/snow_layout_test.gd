extends Node3D
## Tests atlas packing with synthetic surfaces.

## Run in a debug build with the snow autoloads at either atlas resolution.

## Surface factory for one scene-wide allocation batch.
func _surface(parent: Node, size: Vector2, density: float, protect := false) -> Variant:
	var body = preload("../scenes/unified_snow.tscn").instantiate()
	body.metres = size
	body.texels_per_square_metre = density
	body.protect_density = protect
	body.no_collision = true
	body.levels = 0
	parent.add_child(body)
	return body

## Validate literal density, protected overflow, late arrivals and impossible layouts.
func _ready() -> void:
	var side := SnowComputeManager.atlas_resolution
	var scene := Node3D.new()
	var a = _surface(scene, Vector2(8, 4), 16384)
	var b = _surface(scene, Vector2(4, 4), 16384)
	var main = _surface(scene, Vector2(16, 16), pow((side - 256) / 16.0, 2), true)
	var raised = _surface(scene, Vector2(2, 4), 4096, true)
	add_child(scene)
	assert(main.pixels == Rect2i(0, 0, side - 256, side - 256))
	assert(raised.pixels.size == Vector2i(128, 256))
	assert(a.effective_density == 4096.0)
	assert(b.effective_density == a.effective_density)
	var previous: Rect2i = a.pixels
	var late = _surface(scene, Vector2(1, 2), 1024)
	assert(late.pixels.size == Vector2i(32, 64) and a.pixels == previous)
	for body in scene.get_children():
		assert(SnowSurfaceManager.surfaces.has(body))
		assert(Rect2i(0, 0, side, side).encloses(body.pixels))
		for other in scene.get_children():
			assert(other == body or not body.pixels.intersects(other.pixels))
	scene.free()
	var demo = preload("../scenes/snow_experiment.tscn").instantiate()
	add_child(demo)
	assert(demo.get_node("Field").pixels.size == Vector2i(1792, 1792))
	assert(demo.get_node("Snippet").pixels.size == Vector2i(240, 400))
	demo.free()
	var invalid := Node3D.new()
	_surface(invalid, Vector2(16, 16), 16641, true)
	assert(preload("snow_atlas_layout.gd").plan(invalid.get_children(), 2048).is_empty())
	invalid.free()
	print("Snow layout checks passed at ", side)
	get_tree().quit()
