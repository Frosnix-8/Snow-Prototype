extends Node
## Owns GPU textures, compute passes, dirty tiles and stamp dispatch.
## The storage image receives edits. Materials sample the displayed image after filtering and
## mip generation.

## Every texture here belongs to the snow, so their names do not repeat it.

## Print the atlas resolution at startup.
@export var debug_print := false
## Rendering device of the game. Null in headless runs, where the atlas does not exist and only the collision has snow.
var rd : RenderingDevice

# --- DYNAMIC PATH REFACTOR ---
# Defined as uninitialized properties to prevent static compilation path errors on macOS
## Compute shader that presses and refills snow, snow-stamp.glsl.
var ATLAS_SHADER : RDShaderFile
## Compute shader that eases the displayed snow towards the atlas, snow-stamp-smooth.glsl.
var SMOOTH_SHADER : RDShaderFile
## Optional half-resolution slope cache, populated alongside mip one only. Built by [method require_slopes].
var slope_texture := Texture2DRD.new()
## Compiled snow-slopes.glsl. Invalid until [method require_slopes].
var slope_shader := RID()
## Pipeline of [member slope_shader]. While valid, it replaces the reduction of the first mip.
var slope_pipeline := RID()
## Compute shader that halves the displayed snow for each mip, snow-mipmap.glsl.
var MIPMAP_SHADER : RDShaderFile
## Compute shader of the unused noise map, snow-noise-generation.glsl.
var NOISE_SHADER_DEPRACATED : RDShaderFile
# ------------------------------

## High precision source atlas (R32F, no mips). Stamps write here.
var atlas_texture : RID
## Debug only. Wraps the R32F source atlas so it can be shown in a TextureRect.
var atlas_texture_wrapper : Texture2DRD = Texture2DRD.new()
## R16F mipmapped texture the snow material samples. It interpolates towards the atlas.
var displayed_atlas_texture : RID
## Created once and never replaced, so materials holding it stay valid.
var displayed_atlas_texture_wrapper : Texture2DRD = Texture2DRD.new()

## Compiled [member ATLAS_SHADER].
var shader : RID
## Pipeline of the stamp pass.
var pipeline : RID
## Compiled [member SMOOTH_SHADER].
var smoothing_shader : RID
## Pipeline of the smoothing pass.
var smoothing_pipeline : RID
## Source atlas, displayed atlas and tile list for the smoothing pass.
var smoothing_uniform_set : RID

## Compiled [member NOISE_SHADER_DEPRACATED]. Weather is uniform, so nothing in the game asks for noise.
var noise_shader: RID
## Pipeline of the noise pass.
var noise_pipeline: RID
## Noise texture. Invalid until [method generate_noise_map] is called.
var noise_image_rd: RID
## Binds [member noise_image_rd] to the noise pass.
var noise_uniform_set: RID
## Bridge to [member noise_image_rd] for materials. The snow shader does not read it.
var noise_texture_rd: Texture2DRD
## Seed of the last noise map.
var current_seed: int = 0
## Spatial frequency of the last noise map, per atlas pixel. Higher values give smaller patches.
var current_frequency: float = 0.001
## True once a noise map was requested.
var noise_ready : bool = false

## Both GPU atlases encode compression + snowfall_offset. Physics owns its own weather.
var snowfall_offset := 0.0
## True while snow falls and every surface rises. [SnowSurfaceManager] switches it.
var ambient_accumulation_enabled: bool = false
## Rise in shares of the maximum height per second. Raising it fills marks sooner. [SnowSurfaceManager] sets it.
var ambient_accumulation_rate: float = 0.001

## Compiled [member MIPMAP_SHADER].
var mipmap_shader : RID
## Pipeline of the mip reduction.
var mipmap_pipeline : RID
## One view per mip of [member displayed_atlas_texture], because a compute pass writes a single mip.
var displayed_mip_views : Array[RID] = []
## mip_uniform_sets[i] downsamples mip i into mip i + 1. Built once, since the views never change.
var mip_uniform_sets : Array[RID] = []

## Square atlas side in pixels. Set snow/atlas_resolution before startup (2048 or 4096).
var atlas_resolution: int = 4096 if ProjectSettings.get_setting("snow/atlas_resolution", 2048) == 4096 else 2048
## Mips of the displayed atlas, including the full size. The snow shader reads up to mip 6.
const MIP_LEVELS : int = 7
## Compression uses max blending.
const OP_MAX_COMPRESS : int = 0
## Snow addition uses Accumulative blending.
const OP_ACCUMULATE : int = 1
## Frames the smoothing and mip passes keep running after the last change, so the display can converge.
## The final pass copies the target exactly before half-float conversion.
const SETTLE_FRAMES : int = 3

## A 64-pixel edge maps to exactly one pixel at the coarsest display mip.
const REGION_SIDE := 1 << (MIP_LEVELS - 1)
## Tile keys encode x | (y << 8). Bit 16 requests an exact final half-float conversion.
const EXACT := 1 << 16
## Display updates left for each changed tile, by tile key. The last one converts exactly.
var tile_life: Dictionary[int, int] = {}
## Keys of the tiles that the current smoothing and mip passes work on.
var tile_buffer: RID
## Packed stamps of the current frame. See [method _pack_stamps].
var stamp_buffer: RID
## Which stamps touch which tile. Three words per tile (key, first index, count), then the indices.
var bin_buffer: RID
## Bindings of the stamp pass. Invalid after one of its buffers grew, until the next stamp.
var stamp_set: RID
## Size of [member stamp_buffer] in bytes. It only grows.
var stamp_capacity := 0
## Size of [member bin_buffer] in bytes. It only grows.
var bin_capacity := 0
## Tiles that the smoothing and mip passes work on this frame.
var active_tiles := 0
## True when this frame updates the whole atlas instead of a list of tiles.
var full_pass := false
## True when a full pass copies the target exactly instead of easing towards it.
var exact_pass := false

## How displaced snow moves, shared with the collision workers.
const Physics = preload("../scripts/snow_physics.gd")
## Physical snow works on at most this many tiles at once, 16 MB of copies. Later tiles wait for their turn.
const PHYSICS_TILES := 1024
## Fields that can settle at the same time.
const PHYSICS_FIELDS := 64
## Steps per second of the settling pass, whatever the frame rate.
const PHYSICS_RATE := 30.0
## Distances in metres over which consecutive settling steps move snow. Zero means neighbouring pixels.
const PHYSICS_STRIDES: Array[float] = [0.2, 0.1, 0.05, 0.0]
## Steps without motion after which a tile rests. Keep in sync with SLEEP_AFTER in snow-settle.glsl.
const REST_STEPS := 8
## Steps between two looks at which tiles rest.
const REST_CHECK := 6
## How uneven a fresh rim looks. Only visual.
const RIM_ROUGHNESS := 0.45

## False leaves the plain press-down behavior. Set by the snow/physical_snow project setting.
var physical := Physics.is_enabled()
## Compiled snow-rim.glsl, which piles up displaced snow.
var rim_shader := RID()
## Pipeline of the rim pass.
var rim_pipeline := RID()
## Bindings of the rim pass. Dropped together with [member stamp_set].
var rim_set := RID()
## Compiled snow-settle.glsl, which lets steep snow slide.
var settle_shader := RID()
## Pipeline of the settling pass.
var settle_pipeline := RID()
## Bindings of the settling pass. Invalid after [member scratch_buffer] grew, until the next step.
var settle_set := RID()
## One word per pixel of each working tile. The rim and settling passes take turns using it.
var scratch_buffer := RID()
## Tiles that fit into [member scratch_buffer]. It only grows, up to [constant PHYSICS_TILES].
var scratch_tiles := 0
## Maps every atlas tile to its position in the list being processed, or -1.
var table_buffer := RID()
## Tiles of the current settling step, two words each: the key, then the step of the last edit.
var settle_buffer := RID()
## Pixel rectangle and pixels per metre of each settling field, 32 bytes each.
var field_buffer := RID()
## Settling step in which each atlas tile last moved. Written and read by the shader, which skips resting tiles.
var motion_buffer := RID()
## One word per group of 8 × 8 pixels. The settling pass marks the groups that hold steep snow and skips the others.
var steep_buffer := RID()
## Remaining steps of each settling tile. Keys are the tile coordinates with the field index above bit 16.
var settling: Dictionary[int, int] = {}
## Tiles beside a path that is still being dug, with the keys of [member settling]. They start to settle once it pauses.
var waiting_tiles: Dictionary[int, bool] = {}
## Seconds since the last piece of a path was drawn.
var path_pause := 0.0
## Pixel rectangle of each settling field and its index in the field buffer.
var settling_fields: Dictionary[Rect2i, int] = {}
## Settling steps that are due. Kept below two, so a slow frame cannot cause a burst of steps.
var settle_clock := 0.0
## Settling steps since the start. It also picks the distance and the directions of a step.
var settle_step := 0

## Snowfall is held below the maximum depths in this many turns, one per frame.
const LIMIT_TURNS := 8
## While snow falls, limited snow is lowered by at least this much more than needed, so that it does not have to be
## lowered again every turn. One unit is a full column of 2 m, so this is one millimetre.
const LIMIT_LEAD := 0.0005
## Maximum depths by the pixel rectangle of their field: [code]{grid: Vector2i, lowest: PackedFloat32Array}[/code]. The
## values are the least compression of each spot, and 0 stands for no limit. Empty when no map uses them, and nothing
## below then runs.
var limited_fields: Dictionary[Rect2i, Dictionary] = {}
## Tiles that hold a limited spot, each with the positions of its fields in the shader's list.
var limited_tiles: Dictionary[int, PackedInt32Array] = {}
## The limited tiles split into [constant LIMIT_TURNS] turns, and the snowfall offset up to which each turn is held.
var limit_turns: Array[PackedInt32Array] = []
var limits_hold_until := PackedFloat32Array()
## Next turn to look at.
var limit_turn := 0
## True when every limited tile has to be lowered before the next frame, after a reset or a change of the limits.
var limits_due := false
## Compiled snow-limit.glsl, its pipeline and its bindings. Built with the first limit.
var limit_shader := RID()
var limit_pipeline := RID()
var limit_set := RID()
## Tiles to lower, limited fields, and least compression of each spot, in the layout of snow-limit.glsl.
var limit_jobs_buffer := RID()
var limit_fields_buffer := RID()
var limit_values_buffer := RID()

## Reference path for profiling and comparing the previous global settling behavior.
var regional_updates := true

## Ordered writes drained into one storage buffer each active frame.
## Protect stamp submissions from worker threads while the renderer takes a batch.
var _stamps_mutex := Mutex.new()
## Stamps requested since the last frame, in order. Lock [member _stamps_mutex] before touching it.
var pending_stamps: Array[Dictionary] = []
## Remaining display updates including the final exact conversion.
var settle_frames_left : int = 0

## Fraction of the damped gap blended per 60 Hz frame.
var smoothing_speed : float = 0.4
## Reduces the initial movement for large height differences.
var dampen_factor : float = 4.0

## Invalidate all display levels after atlas initialization, a reset or global snowfall.
func _invalidate_all() -> void:
	tile_life.clear()
	settle_frames_left = SETTLE_FRAMES

## Full passes avoid building a list except when newer stamps overlap a final settle.
func _plan_tiles() -> void:
	full_pass = settle_frames_left > 0
	exact_pass = settle_frames_left == 1
	var side := atlas_resolution >> 6
	var ids := PackedInt32Array()
	var mixed := exact_pass and not tile_life.is_empty()
	if full_pass:
		settle_frames_left -= 1
		if mixed:
			full_pass = false
			exact_pass = false
			for y in side:
				for x in side:
					var key := x | (y << 8)
					ids.append(key if tile_life.has(key) else key | EXACT)
	for key: int in tile_life.keys():
		var life := tile_life[key]
		if not full_pass and not mixed:
			ids.append(key | EXACT if life == 1 else key)
		if life == 1:
			tile_life.erase(key)
		else:
			tile_life[key] = life - 1
	active_tiles = side * side if full_pass else ids.size()
	if not ids.is_empty():
		rd.buffer_update(tile_buffer, 0, ids.size() * 4, ids.to_byte_array())

## Storage bindings are retained until a buffer grows or the manager exits.
func _storage(binding: int, handle: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u.binding = binding
	u.add_id(handle)
	return u

## Compile the passes and create the textures and buffers. The noise texture and the slope cache wait until something
## asks for them.
func _ready() -> void:
	var base_dir : String = get_script().resource_path.get_base_dir()

	ATLAS_SHADER = load(base_dir.path_join("../../snow/compute/snow-stamp.glsl").simplify_path())
	SMOOTH_SHADER = load(base_dir.path_join("../../snow/compute/snow-stamp-smooth.glsl").simplify_path())
	MIPMAP_SHADER = load(base_dir.path_join("../../snow/compute/snow-mipmap.glsl").simplify_path())
	NOISE_SHADER_DEPRACATED = load(base_dir.path_join("../../snow/compute/snow-noise-generation.glsl").simplify_path())

	rd = RenderingServer.get_rendering_device()
	_compile_shader()
	_compile_smoothing_shader()
	_compile_mipmap_shader()
	_compile_noise_shader()
	_compile_physics_shaders()
	_create_atlas()
	tile_buffer = rd.storage_buffer_create(4 * (atlas_resolution >> 6) * (atlas_resolution >> 6))
	_create_displayed_atlas()
	if debug_print:
		print("[SNOW] Atlas resolution %d × %d" % [atlas_resolution, atlas_resolution])

## Build the slope cache for a surface that still takes its normals from the vertices, and fill it with the next pass.
## The smooth surface finds slopes while it filters, so most sessions never pay for this texture and its writes.
func require_slopes() -> void:
	if slope_pipeline.is_valid():
		return
	var kernel: RDShaderFile = load((get_script().resource_path.get_base_dir() as String).path_join("../compute/snow-slopes.glsl").simplify_path())
	slope_shader = rd.shader_create_from_spirv(kernel.get_spirv())
	slope_pipeline = rd.compute_pipeline_create(slope_shader)
	var fmt := RDTextureFormat.new()
	fmt.width = atlas_resolution >> 1
	fmt.height = fmt.width
	fmt.format = RenderingDevice.DATA_FORMAT_R16G16_SFLOAT
	fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	slope_texture.texture_rd_rid = rd.texture_create(fmt, RDTextureView.new())
	for handle in mip_uniform_sets:
		rd.free_rid(handle)
	_create_mip_uniform_sets()
	publish_initial_atlas()

## Returns the texture the snow material should sample.
func get_snow_display_texture() -> Texture2DRD:
	return displayed_atlas_texture_wrapper

## Build the stamp compute pipeline.
func _compile_shader() -> void:
	var spirv: RDShaderSPIRV = ATLAS_SHADER.get_spirv()
	shader = rd.shader_create_from_spirv(spirv)
	pipeline = rd.compute_pipeline_create(shader)

## Build the display filtering pipeline.
func _compile_smoothing_shader() -> void:
	var spirv: RDShaderSPIRV = SMOOTH_SHADER.get_spirv()
	smoothing_shader = rd.shader_create_from_spirv(spirv)
	smoothing_pipeline = rd.compute_pipeline_create(smoothing_shader)

## Compile mip reduction.
func _compile_mipmap_shader() -> void:
	var spirv : RDShaderSPIRV = MIPMAP_SHADER.get_spirv()
	mipmap_shader = rd.shader_create_from_spirv(spirv)
	mipmap_pipeline = rd.compute_pipeline_create(mipmap_shader)

## Compile the rim and settling passes and allocate the buffers whose size never changes.
func _compile_physics_shaders() -> void:
	# Headless runs have no GPU. The collision still uses physical snow there.
	if rd == null:
		physical = false
		return
	var folder: String = get_script().resource_path.get_base_dir().path_join("../compute").simplify_path()
	rim_shader = rd.shader_create_from_spirv((load(folder.path_join("snow-rim.glsl")) as RDShaderFile).get_spirv())
	rim_pipeline = rd.compute_pipeline_create(rim_shader)
	settle_shader = rd.shader_create_from_spirv((load(folder.path_join("snow-settle.glsl")) as RDShaderFile).get_spirv())
	settle_pipeline = rd.compute_pipeline_create(settle_shader)
	var side := atlas_resolution >> 6
	table_buffer = rd.storage_buffer_create(4 * side * side)
	settle_buffer = rd.storage_buffer_create(8 * PHYSICS_TILES)
	field_buffer = rd.storage_buffer_create(32 * PHYSICS_FIELDS)
	var never := PackedInt32Array()
	never.resize(side * side)
	motion_buffer = rd.storage_buffer_create(4 * side * side, never.to_byte_array())
	_reserve_scratch(1)

## Compile noise generation.
func _compile_noise_shader() -> void:
	var spirv: RDShaderSPIRV = NOISE_SHADER_DEPRACATED.get_spirv()
	noise_shader = rd.shader_create_from_spirv(spirv)
	noise_pipeline = rd.compute_pipeline_create(noise_shader)

## Sets up the source atlas as a black R32F texture. Also safe to call again to reset the snow.
func _create_atlas(initial_value: float = 0.0) -> void:
	# Resets reuse the same texture, wrapper and uniform sets.
	if not atlas_texture.is_valid():
		var fmt := RDTextureFormat.new()
		fmt.width = atlas_resolution
		fmt.height = atlas_resolution
		fmt.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
		fmt.usage_bits = (
			RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
			| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
			| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
			| RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
		)

		var view := RDTextureView.new()
		atlas_texture = rd.texture_create(fmt, view)
		atlas_texture_wrapper.texture_rd_rid = atlas_texture
	# Clear on the device to avoid encoding millions of floats during match resets.
	rd.texture_clear(atlas_texture, Color(initial_value, 0, 0), 0, 1, 0, 1)
	_stamps_mutex.lock()
	pending_stamps.clear()
	_stamps_mutex.unlock()
	settling.clear()
	waiting_tiles.clear()
	settling_fields.clear()
	_set_snowfall(0.0)
	_invalidate_all()
	limits_due = true

## Sets up the R16F mipmapped texture the material samples. Created once.
func _create_displayed_atlas() -> void:
	var fmt := RDTextureFormat.new()
	fmt.width = atlas_resolution
	fmt.height = atlas_resolution
	fmt.format = RenderingDevice.DATA_FORMAT_R16_SFLOAT
	fmt.set_mipmaps(MIP_LEVELS)
	fmt.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	# The debug regression scene reads every mip. Release builds need no readback.
	if OS.is_debug_build():
		fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	var view := RDTextureView.new()
	displayed_atlas_texture = rd.texture_create(fmt, view)

	if not displayed_atlas_texture.is_valid():
		push_error("Failed to create displayed atlas texture.")
		return

	var total_size : int = 0
	for mip in MIP_LEVELS:
		var resolution : int = atlas_resolution >> mip
		total_size += resolution * resolution

	var initial_data := PackedByteArray()
	initial_data.resize(total_size * 2) # zero-filled
	rd.texture_update(displayed_atlas_texture, 0, initial_data)

	displayed_atlas_texture_wrapper.texture_rd_rid = displayed_atlas_texture

	_create_displayed_mip_views()
	_create_mip_uniform_sets()
	_create_smoothing_uniform_set()

## Create per-level views of the displayed atlas.
func _create_displayed_mip_views() -> void:
	displayed_mip_views.clear()

	for mip in range(MIP_LEVELS):
		var view := RDTextureView.new()
		var mip_texture : RID = rd.texture_create_shared_from_slice(
			view,
			displayed_atlas_texture,
			0, # array layer
			mip, # mip level
			1, # mip levels exposed by this view
			RenderingDevice.TEXTURE_SLICE_2D
		)
		if not mip_texture.is_valid():
			push_error("Failed to create displayed mip view %d." % mip)
			continue
		displayed_mip_views.append(mip_texture)

## One uniform set per mip step (mip N-1 -> mip N), built once and reused every frame.
func _create_mip_uniform_sets() -> void:
	mip_uniform_sets.clear()
	if displayed_mip_views.size() != MIP_LEVELS:
		push_error("Cannot create mip uniform sets: not all mip views were created.")
		return

	for mip in range(1, MIP_LEVELS):
		var source_uniform := RDUniform.new()
		source_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		source_uniform.binding = 0
		source_uniform.add_id(displayed_mip_views[mip - 1])

		var destination_uniform := RDUniform.new()
		destination_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		destination_uniform.binding = 1
		destination_uniform.add_id(displayed_mip_views[mip])

		var bindings := [source_uniform, destination_uniform, _storage(2, tile_buffer)]
		var kernel := mipmap_shader
		if mip == 1 and slope_pipeline.is_valid():
			var slopes := RDUniform.new()
			slopes.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
			slopes.binding = 3
			slopes.add_id(slope_texture.texture_rd_rid)
			bindings.append(slopes)
			kernel = slope_shader
		mip_uniform_sets.append(rd.uniform_set_create(bindings, kernel, 0))

## Binds atlas (binding 0) and displayed texture (binding 1) for the smoothing pass.
## Must be rebuilt whenever the atlas is recreated.
func _create_smoothing_uniform_set() -> void:
	if smoothing_uniform_set.is_valid():
		rd.free_rid(smoothing_uniform_set)

	var uniform_target := RDUniform.new()
	uniform_target.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform_target.binding = 0
	uniform_target.add_id(atlas_texture)

	var uniform_displayed := RDUniform.new()
	uniform_displayed.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform_displayed.binding = 1
	uniform_displayed.add_id(displayed_atlas_texture)

	smoothing_uniform_set = rd.uniform_set_create([uniform_target, uniform_displayed, _storage(2, tile_buffer)], smoothing_shader, 0)

## Allocate the noise field.
func _create_noise_image() -> void:
	var fmt: RDTextureFormat = RDTextureFormat.new()
	fmt.width = atlas_resolution
	fmt.height = atlas_resolution
	fmt.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	fmt.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	var view: RDTextureView = RDTextureView.new()
	noise_image_rd = rd.texture_create(fmt, view)

	noise_texture_rd = Texture2DRD.new()
	noise_texture_rd.texture_rd_rid = noise_image_rd

## Downsamples mip N-1 into mip N of the displayed texture, using the cached uniform sets.
func _generate_atlas_mipmaps() -> void:
	if mip_uniform_sets.size() != MIP_LEVELS - 1:
		push_error("Cannot generate mipmaps: mip uniform sets were not created.")
		return

	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, slope_pipeline if slope_pipeline.is_valid() else mipmap_pipeline)

	for mip in range(1, MIP_LEVELS):
		if mip == 2 and slope_pipeline.is_valid():
			rd.compute_list_bind_compute_pipeline(list, mipmap_pipeline)
		rd.compute_list_bind_uniform_set(list, mip_uniform_sets[mip - 1], 0)

		var side := (atlas_resolution if full_pass else REGION_SIDE) >> mip
		var params := PackedInt32Array([side, int(full_pass), 0, 0]).to_byte_array()
		rd.compute_list_set_push_constant(list, params, 16)
		var groups := (side + 7) >> 3
		rd.compute_list_dispatch(list, groups, groups, 1 if full_pass else active_tiles)
		if mip < MIP_LEVELS - 1:
			rd.compute_list_add_barrier(list)

	rd.compute_list_end()

## Populate noise using seed and spatial frequency.
func generate_noise_map(seed_value: int, frequency: float = 0.01) -> void:
	# Uniform weather needs no noise texture. Allocate it only on an explicit request.
	if not noise_image_rd.is_valid():
		_create_noise_image()
	current_seed = seed_value
	current_frequency = frequency

	var noise_uniform: RDUniform = RDUniform.new()
	noise_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	noise_uniform.binding = 0
	noise_uniform.add_id(noise_image_rd)

	if noise_uniform_set.is_valid():
		rd.free_rid(noise_uniform_set)
	noise_uniform_set = rd.uniform_set_create([noise_uniform], noise_shader, 0)

	var push_constant: PackedByteArray = PackedByteArray()
	push_constant.resize(16)
	push_constant.encode_s32(0, seed_value)
	push_constant.encode_float(4, frequency)
	push_constant.encode_s32(8, atlas_resolution)
	push_constant.encode_float(12, 0.0)

	var list: int = rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, noise_pipeline)
	rd.compute_list_bind_uniform_set(list, noise_uniform_set, 0)
	rd.compute_list_set_push_constant(list, push_constant, push_constant.size())
	@warning_ignore("integer_division")
	rd.compute_list_dispatch(list, atlas_resolution / 8, atlas_resolution / 8, 1)
	rd.compute_list_end()
	noise_ready = true

## Replace the previous map immediately. Subsequent stamps still ease in.
func publish_initial_atlas() -> void:
	_hold_due_limits()
	tile_life.clear()
	settle_frames_left = 1
	_plan_tiles()
	_smooth_atlas_step(0.0)
	_generate_atlas_mipmaps()

## One normalized depth unit equals a full column. Never apply this to CPU samples.
func _set_snowfall(value: float) -> void:
	snowfall_offset = value
	RenderingServer.global_shader_parameter_set(&"snowfall_offset", value)

## Apply edits at the old depth, then advance every surface and caster together.
## Rebase after one full column to bound half-float error during long storms.
func _process(delta: float) -> void:
	_stamps_mutex.lock()
	var stamps := pending_stamps
	pending_stamps = []
	_stamps_mutex.unlock()
	_hold_due_limits()
	if not regional_updates and not stamps.is_empty():
		_invalidate_all()
	if not stamps.is_empty():
		_draw_stamps(stamps)
	_release_path(delta)
	_settle_snow(delta)
	var rebase := 0.0
	if ambient_accumulation_enabled and ambient_accumulation_rate > 0.0:
		var accumulated := snowfall_offset + ambient_accumulation_rate * delta
		if accumulated >= 1.0:
			rebase = accumulated
			_set_snowfall(0.0)
			settle_frames_left = maxi(settle_frames_left, 1)
			limits_hold_until.fill(0.0)
		else:
			_set_snowfall(accumulated)
			_hold_limits_in_storm(ambient_accumulation_rate * delta)
	if settle_frames_left <= 0 and tile_life.is_empty():
		active_tiles = 0
		return
	_plan_tiles()
	_smooth_atlas_step(delta, rebase)
	_generate_atlas_mipmaps()

## The atlas image as a uniform for the passes that edit it.
func _atlas_uniform() -> RDUniform:
	var image := RDUniform.new()
	image.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	image.binding = 0
	image.add_id(atlas_texture)
	return image

## Grow the per-pixel scratch buffer to hold [param count] tiles. Sets that used the old buffer are dropped.
func _reserve_scratch(count: int) -> void:
	if count <= scratch_tiles:
		return
	for handle in [stamp_set, rim_set, settle_set, scratch_buffer, steep_buffer]:
		if handle.is_valid():
			rd.free_rid(handle)
	stamp_set = RID()
	rim_set = RID()
	settle_set = RID()
	scratch_tiles = mini(nearest_po2(maxi(64, count)), PHYSICS_TILES)
	scratch_buffer = rd.storage_buffer_create(scratch_tiles * 64 * 64 * 4)
	steep_buffer = rd.storage_buffer_create(scratch_tiles * 64 * 4)

## Tell the shaders where to find each tile of the list being processed.
func _upload_table(keys: PackedInt32Array) -> void:
	if rd == null:
		return
	var side := atlas_resolution >> 6
	var table := PackedInt32Array()
	table.resize(side * side)
	table.fill(-1)
	for i in keys.size():
		table[((keys[i] >> 8) & 255) * side + (keys[i] & 255)] = i
	rd.buffer_update(table_buffer, 0, table.size() * 4, table.to_byte_array())

## Keep the tiles around a physical stamp settling for a while. [param lo] and [param hi] are inclusive pixels. With
## [param waits], tiles that rest go on resting until the path is dug.
func _wake_tiles(lo: Vector2i, hi: Vector2i, bounds: Rect2i, pixels_per_metre: Vector2, waits: bool) -> void:
	if rd == null: # Headless runs have no GPU.
		return
	if not settling_fields.has(bounds):
		if settling_fields.size() >= PHYSICS_FIELDS:
			return
		var index := settling_fields.size()
		settling_fields[bounds] = index
		var data := PackedInt32Array([bounds.position.x, bounds.position.y, bounds.end.x, bounds.end.y]).to_byte_array()
		data.append_array(PackedFloat32Array([pixels_per_metre.x, pixels_per_metre.y, 0.0, 0.0]).to_byte_array())
		rd.buffer_update(field_buffer, index * 32, 32, data)
	# Snow slides well under half a metre past the rim.
	var margin := Vector2i((pixels_per_metre * 0.5).ceil())
	lo = (lo - margin).max(bounds.position)
	hi = (hi + margin).min(bounds.end - Vector2i.ONE)
	var steps := ceili(Physics.SETTLE_SECONDS * PHYSICS_RATE)
	var field := settling_fields[bounds] << 16
	for y in range(lo.y >> 6, (hi.y >> 6) + 1):
		for x in range(lo.x >> 6, (hi.x >> 6) + 1):
			var key := x | (y << 8) | field
			if waits:
				waiting_tiles[key] = true
			else:
				settling[key] = steps

## Let the tiles beside a path settle once the digging has paused, like the collision does.
func _release_path(delta: float) -> void:
	path_pause += delta
	if waiting_tiles.is_empty() or path_pause < Physics.PATH_PAUSE_S:
		return
	var steps := ceili(Physics.SETTLE_SECONDS * PHYSICS_RATE)
	for key in waiting_tiles:
		settling[key] = steps
	waiting_tiles.clear()

## Forget the tiles whose snow has come to rest, so that they no longer cost anything. [param data] is the motion buffer
## as it was after step [param seen]. It arrives a few frames late, which only delays this.
func _drop_resting_tiles(data: PackedByteArray, seen: int) -> void:
	var moved := data.to_int32_array()
	var side := atlas_resolution >> 6
	var full := ceili(Physics.SETTLE_SECONDS * PHYSICS_RATE)
	for key: int in settling.keys():
		# The step of the last edit follows from the steps that remain.
		if seen - (settle_step - full + settling[key]) <= REST_STEPS:
			continue
		var tile := Vector2i(key & 255, (key >> 8) & 255)
		var last := 0
		for y in range(maxi(tile.y - 1, 0), mini(tile.y + 2, side)):
			for x in range(maxi(tile.x - 1, 0), mini(tile.x + 2, side)):
				last = maxi(last, moved[y * side + x])
		if seen - last > REST_STEPS:
			settling.erase(key)

## Slide snow that is too steep, at a fixed rate. Tiles settle until they rest, or for SETTLE_SECONDS at most.
func _settle_snow(delta: float) -> void:
	if settling.is_empty():
		settle_clock = 0.0
		return
	settle_clock = minf(settle_clock + delta * PHYSICS_RATE, 2.0)
	while settle_clock >= 0.999 and not settling.is_empty():
		settle_clock = maxf(settle_clock - 1.0, 0.0)
		var keys := PackedInt32Array(settling.keys().slice(0, PHYSICS_TILES))
		settle_step += 1
		var entries := PackedInt32Array()
		var full := ceili(Physics.SETTLE_SECONDS * PHYSICS_RATE)
		for key in keys:
			entries.append(key)
			entries.append(settle_step - full + settling[key])
			settling[key] -= 1
			if settling[key] <= 0:
				settling.erase(key)
			if settle_frames_left < SETTLE_FRAMES:
				tile_life[key & 0xFFFF] = SETTLE_FRAMES
		_reserve_scratch(keys.size())
		if not settle_set.is_valid():
			settle_set = rd.uniform_set_create([_atlas_uniform(), _storage(1, settle_buffer), _storage(2, table_buffer),
					_storage(3, scratch_buffer), _storage(4, field_buffer), _storage(5, motion_buffer), _storage(6, steep_buffer)], settle_shader, 0)
		rd.buffer_update(settle_buffer, 0, entries.size() * 4, entries.to_byte_array())
		_upload_table(keys)
		var values := Physics.current
		var stride := PHYSICS_STRIDES[settle_step % PHYSICS_STRIDES.size()]
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, settle_pipeline)
		rd.compute_list_bind_uniform_set(list, settle_set, 0)
		for mode: int in [2, 0, 1]:
			var params := PackedFloat32Array([snowfall_offset, stride, mode, SnowSurface.SNOW_MAX_HEIGHT,
					values.stable_slope, values.narrow_slope, values.narrow_start, values.narrow_full,
					Physics.NARROW_REACH, values.flow, values.slide_keep, settle_step]).to_byte_array()
			rd.compute_list_set_push_constant(list, params, params.size())
			rd.compute_list_dispatch(list, 8, 8, keys.size())
			if mode != 1:
				rd.compute_list_add_barrier(list)
		rd.compute_list_end()
		_hold_limits(keys)
		if settle_step % REST_CHECK == 0:
			rd.buffer_get_data_async(motion_buffer, _drop_resting_tiles.bind(settle_step))

## Geometric growth avoids per-frame RID churn. Upload both arrays before recording.
func _upload_stamps(data: PackedByteArray, bins: PackedByteArray) -> void:
	if data.size() > stamp_capacity or bins.size() > bin_capacity:
		for handle in [stamp_set, rim_set, stamp_buffer, bin_buffer]:
			if handle.is_valid():
				rd.free_rid(handle)
		stamp_set = RID()
		rim_set = RID()
		stamp_capacity = maxi(stamp_capacity, nearest_po2(maxi(4096, data.size())))
		bin_capacity = maxi(bin_capacity, nearest_po2(maxi(16384, bins.size())))
		stamp_buffer = rd.storage_buffer_create(stamp_capacity)
		bin_buffer = rd.storage_buffer_create(bin_capacity)
	if not stamp_set.is_valid():
		var bindings := [_atlas_uniform(), _storage(1, stamp_buffer), _storage(2, bin_buffer), _storage(3, scratch_buffer)]
		stamp_set = rd.uniform_set_create(bindings, shader, 0)
		rim_set = rd.uniform_set_create(bindings + [_storage(4, table_buffer)], rim_shader, 0)
	rd.buffer_update(stamp_buffer, 0, data.size(), data)
	rd.buffer_update(bin_buffer, 0, bins.size(), bins)

## Draw the stamps of a frame in order. Stamps drawn together pile up their rims together, so every piece of a path is
## drawn alone. Otherwise the frame rate and the network would shape its walls.
func _draw_stamps(stamps: Array[Dictionary]) -> void:
	var together: Array[Dictionary] = []
	for stamp in stamps:
		if stamp.waits:
			if not together.is_empty():
				_apply_pending_stamps(together)
				together = []
			_apply_pending_stamps([stamp])
		else:
			together.append(stamp)
	if not together.is_empty():
		_apply_pending_stamps(together)

## Each tile owns its pixels. Preserve insertion order for mixed compression and refill.
func _apply_pending_stamps(stamps: Array[Dictionary]) -> void:
	var bins: Dictionary[int, Array] = {}
	var rims := false
	for i in stamps.size():
		var stamp := stamps[i]
		var center: Vector2 = stamp.uv * atlas_resolution
		var radius: Vector2 = stamp.radii * atlas_resolution
		var bounds: Rect2i = stamp.bounds
		var metres: float = stamp.metres
		var pixels_per_metre := radius / metres if metres > 0.0 else Vector2.ZERO
		if stamp.displaced > 0.0:
			# The rim lies outside the stamp.
			radius += Physics.current.rim_width_around(metres) * pixels_per_metre
			rims = true
		var lo := Vector2i((center - radius).floor()).max(bounds.position)
		var hi := Vector2i((center + radius).ceil()).min(bounds.end - Vector2i.ONE)
		if lo.x > hi.x or lo.y > hi.y:
			continue
		if metres > 0.0:
			_wake_tiles(lo, hi, bounds, pixels_per_metre, stamp.waits)
			if stamp.waits:
				path_pause = 0.0
		for y in range(lo.y >> 6, (hi.y >> 6) + 1):
			for x in range(lo.x >> 6, (hi.x >> 6) + 1):
				var key := x | (y << 8)
				if not bins.has(key):
					bins[key] = []
				bins[key].append(i)
	if not bins.is_empty():
		var words := PackedInt32Array()
		words.resize(3 * bins.size())
		var offset := 0
		for key: int in bins:
			var indices: Array = bins[key]
			words[offset] = key
			words[offset + 1] = words.size()
			words[offset + 2] = indices.size()
			offset += 3
			for index: int in indices:
				words.append(index)
			if settle_frames_left < SETTLE_FRAMES:
				tile_life[key] = SETTLE_FRAMES
		# A huge batch only presses. The shader packs stamp indices into 16 bits.
		rims = rims and bins.size() <= PHYSICS_TILES and stamps.size() < 0xFFFF
		if rims:
			_reserve_scratch(bins.size())
			_upload_table(PackedInt32Array(bins.keys()))
		_upload_stamps(_pack_stamps(stamps), words.to_byte_array())
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, pipeline)
		rd.compute_list_bind_uniform_set(list, stamp_set, 0)
		var weather := PackedFloat32Array([snowfall_offset, float(rims), 0.0, 0.0])
		rd.compute_list_set_push_constant(list, weather.to_byte_array(), 16)
		rd.compute_list_dispatch(list, 8, 8, bins.size())
		if rims:
			rd.compute_list_add_barrier(list)
			rd.compute_list_bind_compute_pipeline(list, rim_pipeline)
			rd.compute_list_bind_uniform_set(list, rim_set, 0)
			var values := Physics.current
			var params := PackedFloat32Array([snowfall_offset, values.rim_width, values.rim_min_width, RIM_ROUGHNESS,
					values.rim_max_width, 0.0, 0.0, 0.0])
			rd.compute_list_set_push_constant(list, params.to_byte_array(), 32)
			rd.compute_list_dispatch(list, 8, 8, bins.size())
		rd.compute_list_end()
		_hold_limits(PackedInt32Array(bins.keys()))

#region Maximum depth

# ============ MAIN: keep snow below the maximum depths ============
# Everything that raises snow ends with one of the three functions below, which lower the touched tiles back to their
# limits: resets with _hold_due_limits, stamps and settling with _hold_limits, and snowfall with _hold_limits_in_storm.
# The collision applies the same limits on its own, see Chunk.limits in snow_chunk_batch.gd.

## Lower every limited tile after a reset or a change of the limits.
func _hold_due_limits() -> void:
	if not limits_due:
		return
	limits_due = false
	_hold_limits(PackedInt32Array(limited_tiles.keys()))
	limits_hold_until.fill(0.0)

## Lower the limited spots among the tiles [param keys]. Bits above the tile coordinates are ignored. Tiles without a
## limited spot cost nothing.
func _hold_limits(keys: PackedInt32Array) -> void:
	if limited_tiles.is_empty():
		return
	# Settling lists a tile once for each field that moves in it.
	var tiles: Dictionary[int, bool] = {}
	for key in keys:
		if limited_tiles.has(key & 0xFFFF):
			tiles[key & 0xFFFF] = true
	var jobs := PackedInt32Array()
	for tile in tiles:
		for field in limited_tiles[tile]:
			jobs.append(tile)
			jobs.append(field)
	_lower_tiles(jobs, _limit_lead(ambient_accumulation_rate / 60.0) if ambient_accumulation_enabled else 0.0)

## Lower one turn of the limited tiles, if the snow that fell since the last time could already show above its limit.
## [param fallen] is the snowfall of this frame.
func _hold_limits_in_storm(fallen: float) -> void:
	if limited_tiles.is_empty():
		return
	limit_turn = (limit_turn + 1) % LIMIT_TURNS
	# The next look at this turn comes a full round later.
	if snowfall_offset + fallen * LIMIT_TURNS * 1.5 <= limits_hold_until[limit_turn]:
		return
	var lead := _limit_lead(fallen)
	var jobs := PackedInt32Array()
	for key in limit_turns[limit_turn]:
		for field in limited_tiles[key]:
			jobs.append(key)
			jobs.append(field)
		# One exact copy brings the change to the screen, unless a newer edit is still easing in.
		if settle_frames_left <= 0 and not tile_life.has(key):
			tile_life[key] = 1
	_lower_tiles(jobs, lead)
	limits_hold_until[limit_turn] = snowfall_offset + lead

## How much further than needed to lower limited snow while [param fallen] falls per frame.
func _limit_lead(fallen: float) -> float:
	return maxf(LIMIT_LEAD, fallen * LIMIT_TURNS * 3.0)

## Run snow-limit.glsl over [param jobs], pairs of a tile and a field.
func _lower_tiles(jobs: PackedInt32Array, lead: float) -> void:
	if jobs.is_empty():
		return
	rd.buffer_update(limit_jobs_buffer, 0, jobs.size() * 4, jobs.to_byte_array())
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, limit_pipeline)
	rd.compute_list_bind_uniform_set(list, limit_set, 0)
	rd.compute_list_set_push_constant(list, PackedFloat32Array([snowfall_offset + lead, 0.0, 0.0, 0.0]).to_byte_array(), 16)
	@warning_ignore("integer_division")
	rd.compute_list_dispatch(list, 8, 8, jobs.size() / 2)
	rd.compute_list_end()

## Keep the snow in the pixel rectangle [param bounds] below a maximum depth for each spot. [param lowest] holds the least
## compression, from 0 (no limit) to 1 (always bare), of [param grid] values whose first and last lie on the border.
## Snow that is already deeper is lowered with the next frame.
func limit_region(bounds: Rect2i, lowest: PackedFloat32Array, grid: Vector2i) -> void:
	limited_fields[bounds] = {&"grid": grid, &"lowest": lowest}
	_rebuild_limits()

## Forget the maximum depths of the field at [param bounds]. The snow stays as it is until something raises it.
func release_limits(bounds: Rect2i) -> void:
	if limited_fields.erase(bounds):
		_rebuild_limits()

## Upload the limits of all fields and list the tiles that hold them.
func _rebuild_limits() -> void:
	if rd == null: # Headless runs have no GPU. The collision limits its snow without it.
		return
	limited_tiles.clear()
	_free_limits()
	var fields := PackedInt32Array()
	var values := PackedFloat32Array()
	for bounds in limited_fields:
		var grid: Vector2i = limited_fields[bounds].grid
		var lowest: PackedFloat32Array = limited_fields[bounds].lowest
		@warning_ignore("integer_division")
		_list_limited_tiles(bounds, lowest, grid, fields.size() / 8)
		fields.append_array([bounds.position.x, bounds.position.y, bounds.end.x, bounds.end.y, values.size(), grid.x, grid.y, 0])
		values.append_array(lowest)
	limit_turns.clear()
	for i in LIMIT_TURNS:
		limit_turns.append(PackedInt32Array())
	var jobs := 0
	var turn := 0
	for key in limited_tiles:
		limit_turns[turn].append(key)
		turn = (turn + 1) % LIMIT_TURNS
		jobs += limited_tiles[key].size()
	limits_hold_until.resize(LIMIT_TURNS)
	limits_due = true
	if limited_tiles.is_empty():
		return
	if not limit_shader.is_valid():
		var folder: String = get_script().resource_path.get_base_dir().path_join("../compute").simplify_path()
		limit_shader = rd.shader_create_from_spirv((load(folder.path_join("snow-limit.glsl")) as RDShaderFile).get_spirv())
		limit_pipeline = rd.compute_pipeline_create(limit_shader)
	limit_jobs_buffer = rd.storage_buffer_create(8 * jobs)
	limit_fields_buffer = rd.storage_buffer_create(fields.size() * 4, fields.to_byte_array())
	limit_values_buffer = rd.storage_buffer_create(values.size() * 4, values.to_byte_array())
	limit_set = rd.uniform_set_create([_atlas_uniform(), _storage(1, limit_jobs_buffer), _storage(2, limit_fields_buffer),
			_storage(3, limit_values_buffer)], limit_shader, 0)

## Add the tiles of [param bounds] that hold a limited spot to [member limited_tiles], as field number [param index].
func _list_limited_tiles(bounds: Rect2i, lowest: PackedFloat32Array, grid: Vector2i, index: int) -> void:
	var per_pixel := Vector2(grid - Vector2i.ONE) / Vector2(bounds.size)
	for y in range(bounds.position.y >> 6, ((bounds.end.y - 1) >> 6) + 1):
		for x in range(bounds.position.x >> 6, ((bounds.end.x - 1) >> 6) + 1):
			# Every value that a pixel of the tile blends in.
			var first := Vector2i((Vector2(Vector2i(x, y) * 64 - bounds.position) * per_pixel).floor()).max(Vector2i.ZERO)
			var last := Vector2i((Vector2(Vector2i(x + 1, y + 1) * 64 - bounds.position) * per_pixel).ceil()).min(grid - Vector2i.ONE)
			var is_limited := false
			for row in range(first.y, last.y + 1):
				for column in range(first.x, last.x + 1):
					is_limited = is_limited or lowest[row * grid.x + column] > 0.0
			if is_limited:
				var key := x | (y << 8)
				var fields: PackedInt32Array = limited_tiles.get(key, PackedInt32Array())
				fields.append(index)
				limited_tiles[key] = fields

## Release the buffers of the limits. The shader stays for the next ones.
func _free_limits() -> void:
	for handle: RID in [limit_set, limit_jobs_buffer, limit_fields_buffer, limit_values_buffer]:
		if handle.is_valid():
			rd.free_rid(handle)
	limit_set = RID()
	limit_jobs_buffer = RID()
	limit_fields_buffer = RID()
	limit_values_buffer = RID()

#endregion

## Only a rebase subtracts stored depth. Ordinary storms move the sampling origin.
func _smooth_atlas_step(delta: float, rebase := 0.0) -> void:
	var speed := 1.0 - pow(1.0 - clampf(smoothing_speed, 0.0, 1.0), delta * 60.0)
	var params := PackedFloat32Array([speed, dampen_factor, rebase,
			float(int(full_pass) + int(exact_pass)), snowfall_offset, 0.0, 0.0, 0.0]).to_byte_array()
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, smoothing_pipeline)
	rd.compute_list_bind_uniform_set(list, smoothing_uniform_set, 0)
	rd.compute_list_set_push_constant(list, params, params.size())
	var groups := (atlas_resolution >> 3) if full_pass else 8
	rd.compute_list_dispatch(list, groups, groups, 1 if full_pass else active_tiles)
	rd.compute_list_end()

## Legacy circular stamps may cross any number of contiguous six-metre tiles.
func request_stamp(atlas_uv: Vector2, radius_uv: float, value: float, operation: int = OP_MAX_COMPRESS) -> void:
	request_region_stamp(atlas_uv, Vector2.ONE * radius_uv, value, operation,
			Rect2i(Vector2i.ZERO, Vector2i.ONE * atlas_resolution))

## Queue one normalized stamp clipped to an exclusive pixel rectangle.[br]
## [param metres] is the radius on the ground. Leave it at zero to press without physical snow.
## [param displaced] is the share of the removed snow that piles up around the stamp.
## [param lift] raises the floor of a stamp that presses, as a share of the full height.
## [param waits] keeps the snow around it from sliding until the path that it belongs to is dug.
func request_region_stamp(uv: Vector2, radii: Vector2, value: float, operation: int, bounds: Rect2i,
		metres := 0.0, displaced := 0.0, lift := 0.0, waits := false) -> void:
	if radii.x <= 0 or radii.y <= 0 or value <= 0:
		return
	bounds = bounds.intersection(Rect2i(Vector2i.ZERO, Vector2i.ONE * atlas_resolution))
	if not bounds.has_area():
		return
	if not physical or metres <= 0.0:
		metres = 0.0
		displaced = 0.0
	_stamps_mutex.lock()
	pending_stamps.append({&"uv": uv, &"radii": radii, &"value": value, &"operation": operation,
			&"bounds": bounds, &"metres": metres, &"displaced": displaced if operation == OP_MAX_COMPRESS else 0.0,
			&"lift": lift, &"waits": waits})
	_stamps_mutex.unlock()

## Bytes of one stamp in the format of snow-stamp.glsl and snow-rim.glsl.
const STAMP_BYTES := 56

## std430 record with both reservation bounds, strength, operation, radius in metres, displaced share and lift. Its size
## is a multiple of eight, so four bytes at the end stay unused.
func _pack_stamps(stamps: Array[Dictionary]) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(stamps.size() * STAMP_BYTES)
	var offset := 0
	for stamp in stamps:
		var uv: Vector2 = stamp[&"uv"]
		var radii: Vector2 = stamp[&"radii"]
		var bounds: Rect2i = stamp[&"bounds"]
		bytes.encode_float(offset, uv.x)
		bytes.encode_float(offset + 4, uv.y)
		bytes.encode_float(offset + 8, radii.x)
		bytes.encode_float(offset + 12, radii.y)
		bytes.encode_s32(offset + 16, bounds.end.x)
		bytes.encode_s32(offset + 20, bounds.end.y)
		bytes.encode_float(offset + 24, stamp[&"value"])
		bytes.encode_u32(offset + 28, stamp[&"operation"])
		bytes.encode_s32(offset + 32, bounds.position.x)
		bytes.encode_s32(offset + 36, bounds.position.y)
		bytes.encode_float(offset + 40, stamp[&"metres"])
		bytes.encode_float(offset + 44, stamp[&"displaced"])
		bytes.encode_float(offset + 48, stamp[&"lift"])
		offset += STAMP_BYTES
	return bytes

## Release resources in dependency order, including optional noise bindings.
func _exit_tree() -> void:
	if not rd:
		return
	atlas_texture_wrapper.texture_rd_rid = RID()
	displayed_atlas_texture_wrapper.texture_rd_rid = RID()
	if noise_texture_rd:
		noise_texture_rd.texture_rd_rid = RID()
	for handle in mip_uniform_sets + displayed_mip_views:
		rd.free_rid(handle)
	_free_limits()
	var slopes := slope_texture.texture_rd_rid
	slope_texture.texture_rd_rid = RID()
	for handle in [slopes, slope_pipeline, slope_shader, noise_uniform_set, stamp_set, rim_set, settle_set, smoothing_uniform_set,
			rim_pipeline, settle_pipeline, rim_shader, settle_shader, limit_pipeline, limit_shader,
			scratch_buffer, table_buffer, settle_buffer, field_buffer, motion_buffer, steep_buffer, stamp_buffer, bin_buffer, tile_buffer,
			noise_image_rd, displayed_atlas_texture, atlas_texture, noise_pipeline,
			smoothing_pipeline, mipmap_pipeline, pipeline,
			noise_shader, smoothing_shader, mipmap_shader, shader]:
		if handle.is_valid():
			rd.free_rid(handle)
