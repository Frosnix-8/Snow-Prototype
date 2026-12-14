extends Node3D
## Run this scene directly. Move with arrows, compress with left click, refill with right.

## Scale both reservations with the selected atlas before child initialization.
func _enter_tree() -> void:
	var factor := SnowComputeManager.atlas_resolution >> 11
	for body in [$Field, $Snippet]:
		body.pixels = Rect2i(body.pixels.position * factor, body.pixels.size * factor)

## Start with a visible depression on each surface.
func _ready() -> void:
	$Field.on_explosion(Vector3(43, 0, 0), 14.0, 0.9)
	$Snippet.on_explosion($Snippet.position, 5.0, 0.8)

## Cast against layer eight during physics so the demo uses the gameplay entry points.
func _physics_process(delta: float) -> void:
	var camera: Camera3D = $Camera
	var move := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	camera.position += Vector3(move.x, 0, move.y) * delta * 12.0
	var refill := Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT)
	if not refill and not Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
		return
	var mouse := get_viewport().get_mouse_position()
	var end := camera.position + camera.project_ray_normal(mouse) * 200.0
	var query := PhysicsRayQueryParameters3D.create(camera.position, end, 128)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	if hit.is_empty():
		return
	if refill:
		hit.collider.on_accumulative_exposion(hit.position, 8.0, 0.8)
	else:
		hit.collider.on_explosion(hit.position, 5.0, 0.9)
