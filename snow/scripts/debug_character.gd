extends CharacterBody3D
## Drives movement in the snow test environment.



const SPEED = 5.0
const JUMP_VELOCITY = 6.0
const HEIGHT : float = 2.0
const SNOWHIGH : float = 1.5
const SNOWMED : float = 0.7
const SNOWHIGHMULT : float = 0.2
const SNOWMEDMULT : float = 0.5
@onready var snow_check_ray : RayCast3D = $RayCast3D
@onready var snow_height_ray: RayCast3D = $SnowHeightCheck
## Print snow hits and skipped frames.
@export var debug_print := false
@export var no_gravity := false
@export var have_accumulate_snow_for_some_reason_damn : bool = false
@export var debug_visual : Viewport.DebugDraw = Viewport.DEBUG_DRAW_DISABLED
var did_not_move := false
var ticks := 0
var ticks_since_moved := 0
var last_physics_frame := 0
var dir : Vector3 = Vector3.ZERO
func _ready() -> void:
	Input.mouse_mode =Input.MOUSE_MODE_CAPTURED
	
func _process(_delta: float) -> void:
	get_viewport().debug_draw = debug_visual
	#print("checking visual snow")
	if Engine.get_physics_frames() != last_physics_frame:
		if debug_print:
			print("skipped process frame due to physics frame")
		return
		
	if ticks_since_moved < 3: check_for_snow(dir, true)
	last_physics_frame = Engine.get_physics_frames()
func _physics_process(delta: float) -> void:
	last_physics_frame = Engine.get_physics_frames()
	ticks += 1
	ticks_since_moved += 1
	#if current_tile and ticks % 2 == 0:
		##current_tile.stamp_footstep(snow_check.global_position)
		#print("deforming snow")
	
	# Add the gravity.
	if not is_on_floor() and !no_gravity:
		velocity += get_gravity() * delta

	# Handle jump.
	if Input.is_action_just_pressed("ui_accept") and is_on_floor():
		velocity.y = JUMP_VELOCITY

	# Get the input direction and handle the movement/deceleration.
	# As good practice, you should replace UI actions with custom gameplay actions.
	var input_dir := Input.get_vector("left", "right", "foward", "back")
	var direction :Vector3= ($Pivot.basis * Vector3(input_dir.x, 0, input_dir.y)).normalized()
	var processed_speed : float = SPEED * check_snow_height(direction)
	#print("current speed is ", processed_speed)
	#if direction:
		#velocity.x = direction.x * processed_speed
		#velocity.z = direction.z * processed_speed
	#
	#
		#
	#else:
		#velocity.x = move_toward(velocity.x, 0, processed_speed)
		#velocity.z = move_toward(velocity.z, 0, processed_speed)
	var vertical : float = velocity.y 
	velocity = velocity.move_toward(direction * processed_speed, SPEED * delta )
	velocity.y = vertical
	dir = direction
	#$RayCast3D.position = basis.inverse() * direction  + Vector3(0.0,1.5,0.0)
	if ticks % 1 == 0 and ticks_since_moved < 3:
			if check_for_snow(direction) and debug_print:
				print("hit snow")

	move_and_slide()
	if velocity:
		ticks_since_moved = 0
	
var current_tile : SnowSurface

func check_for_snow(direction : Vector3, visual : bool = false) -> bool:
	var collider :Node3D= snow_check_ray.get_collider()
	if !collider :
		return false
	var potential = collider
	if potential is SnowSurface:
		#print("potential is snow!")
		var pos :Vector3= global_position + direction * 0.3
		var height: float = ((global_position.y - (1.0)))
		if !have_accumulate_snow_for_some_reason_damn:
			potential.stamp_trail(pos, height , visual)
		else:
			potential.add_snow(pos, 1.5, 0.5)
		var speed : int = roundi(velocity.length())
		if ticks % (15 - speed) == 0 and velocity and !have_accumulate_snow_for_some_reason_damn:
			#print("STEP")
			var pair : float = int(ticks % (30 - speed * 2) == 0) * 2 - 1
			potential.stamp_footstep(pos + ($Pivot.basis * Vector3(0.3 * sign(pair), -1.0, 0.0)), height, false)
	return false

##runs by itself. Check height of snow.
func check_snow_height(direction : Vector3) -> float:
	if direction == Vector3.ZERO:
		return 1.0
	var dire :Vector3= direction * 0.5
	snow_height_ray.position = Vector3(dire.x,1.5, dire.z)
	var snow_position : Vector3 = snow_height_ray.get_collision_point()
	if !snow_height_ray.get_collider():
		return 1.0
	var height : float = to_local(snow_position).y + 1.0
	#print("height of snow is ", height)
	if height > SNOWHIGH:
		return SNOWHIGHMULT
	elif height > SNOWMED:
		return SNOWMEDMULT
	return 1.0
	
func boom() -> void:
	if debug_print:
		print("boom")
	var snow : SnowSurface = snow_check_ray.get_collider()
	if !snow:
		return
	if !have_accumulate_snow_for_some_reason_damn:
		snow.dig_crater(global_position, 10.0, 0.9)
	else:
		snow.add_snow(global_position, 10.0, 0.9)

func BFG() -> void:
	#print("BIG FUCKKING BOOM")
	var snow : SnowSurface = snow_check_ray.get_collider()
	if !snow:
		return
	elif !have_accumulate_snow_for_some_reason_damn:
		snow.dig_crater(global_position, 10.0, 2.0)
	else:
		snow.add_snow(global_position, 10.0, 1.0)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		$Pivot/Camera3D.rotation.x -= event.relative.y * 0.001
		$Pivot.rotation.y -= event.relative.x * 0.001
	elif event is InputEventMouseButton:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	elif event.is_action_pressed("ui_down"):
		var amount : float = 1.0 - float(int(have_accumulate_snow_for_some_reason_damn))
		SnowSurfaceManager.reset_all_snow(amount)
	elif event.is_action_pressed("ui_up"):
		have_accumulate_snow_for_some_reason_damn = !have_accumulate_snow_for_some_reason_damn
	
	elif event.is_action_pressed("ui_right"):
		boom()
	elif event.is_action_pressed("ui_cancel"):
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	elif event.is_action_pressed("ui_left"):
		BFG()
	elif event.is_action_pressed("ui_cancel"):
		#print("toggling blizzard")
		SnowSurfaceManager.debug_toggle_snow_storm(0.1)
