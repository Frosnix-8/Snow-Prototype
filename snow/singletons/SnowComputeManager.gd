extends Node
## Owns GPU textures, compute passes, dirty tiles and stamp dispatch.
## The storage image receives edits. Materials sample the displayed image after filtering and
## mip generation.

## Every texture here belongs to the snow, so their names do not repeat it.

## Print the atlas resolution at startup.
@export var debug_print := false
var rd : RenderingDevice

# --- DYNAMIC PATH REFACTOR ---
# Defined as uninitialized properties to prevent static compilation path errors on macOS
var ATLAS_SHADER : RDShaderFile
var SMOOTH_SHADER : RDShaderFile
## Optional half-resolution slope cache, populated alongside mip one only.
var slope_texture := Texture2DRD.new()
var slope_shader := RID()
var slope_pipeline := RID()
var MIPMAP_SHADER : RDShaderFile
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

var shader : RID
var pipeline : RID
var smoothing_shader : RID
var smoothing_pipeline : RID
var smoothing_uniform_set : RID

var noise_shader: RID
var noise_pipeline: RID
var noise_image_rd: RID
var noise_uniform_set: RID
var noise_texture_rd: Texture2DRD # bridged texture for sampling in snow.gdshader
var current_seed: int = 0
var current_frequency: float = 0.001
var noise_ready : bool = false

## Both GPU atlases encode compression + snowfall_offset. Physics owns its own weather.
var snowfall_offset := 0.0
var ambient_accumulation_enabled: bool = false
var ambient_accumulation_rate: float = 0.001 # per tick, tune to taste

var mipmap_shader : RID
var mipmap_pipeline : RID
var displayed_mip_views : Array[RID] = []
## mip_uniform_sets[i] downsamples mip i into mip i + 1. Built once, since the views never change.
var mip_uniform_sets : Array[RID] = []

## Square atlas side in pixels. Set snow/atlas_resolution before startup (2048 or 4096).
var atlas_resolution: int = 4096 if ProjectSettings.get_setting("snow/atlas_resolution", 2048) == 4096 else 2048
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
var tile_life: Dictionary[int, int] = {}
var tile_buffer: RID
var stamp_buffer: RID
var bin_buffer: RID
var stamp_set: RID
var stamp_capacity := 0
var bin_capacity := 0
var active_tiles := 0
var full_pass := false
var exact_pass := false

## Reference path for profiling and comparing the previous global settling behavior.
var regional_updates := true

## Ordered writes drained into one storage buffer each active frame.
## Protect stamp submissions from worker threads while the renderer takes a batch.
var _stamps_mutex := Mutex.new()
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

## Read the local graphics preference before GPU resources and fields are created.
## Environment-selected benchmark variants remain independent of this preference.
func experimental_optimizations_enabled() -> bool:
	if not OS.get_environment("SNOW_SHADING").is_empty():
		return false
	var config := ConfigFile.new()
	return config.load("user://gfx/current_settings.cfg") == OK and config.get_value("effects", "experimental", 0) == 1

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
	if OS.get_environment("SNOW_SHADING") == "cache" or experimental_optimizations_enabled():
		var kernel: RDShaderFile = load(base_dir.path_join("../compute/snow-slopes.glsl").simplify_path())
		slope_shader = rd.shader_create_from_spirv(kernel.get_spirv())
		slope_pipeline = rd.compute_pipeline_create(slope_shader)
		var fmt := RDTextureFormat.new()
		fmt.width = atlas_resolution >> 1
		fmt.height = fmt.width
		fmt.format = RenderingDevice.DATA_FORMAT_R16G16_SFLOAT
		fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		slope_texture.texture_rd_rid = rd.texture_create(fmt, RDTextureView.new())
	_compile_noise_shader()
	_create_atlas()
	tile_buffer = rd.storage_buffer_create(4 * (atlas_resolution >> 6) * (atlas_resolution >> 6))
	_create_displayed_atlas()
	if debug_print:
		print("[SNOW] Atlas resolution %d × %d" % [atlas_resolution, atlas_resolution])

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
	_set_snowfall(0.0)
	_invalidate_all()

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
	if not regional_updates and not stamps.is_empty():
		_invalidate_all()
	if not stamps.is_empty():
		_apply_pending_stamps(stamps)
	var rebase := 0.0
	if ambient_accumulation_enabled and ambient_accumulation_rate > 0.0:
		var accumulated := snowfall_offset + ambient_accumulation_rate * delta
		if accumulated >= 1.0:
			rebase = accumulated
			_set_snowfall(0.0)
			settle_frames_left = maxi(settle_frames_left, 1)
		else:
			_set_snowfall(accumulated)
	if settle_frames_left <= 0 and tile_life.is_empty():
		active_tiles = 0
		return
	_plan_tiles()
	_smooth_atlas_step(delta, rebase)
	_generate_atlas_mipmaps()

## Geometric growth avoids per-frame RID churn. Upload both arrays before recording.
func _upload_stamps(data: PackedByteArray, bins: PackedByteArray) -> void:
	if data.size() > stamp_capacity or bins.size() > bin_capacity:
		for handle in [stamp_set, stamp_buffer, bin_buffer]:
			if handle.is_valid():
				rd.free_rid(handle)
		stamp_capacity = maxi(stamp_capacity, nearest_po2(maxi(4096, data.size())))
		bin_capacity = maxi(bin_capacity, nearest_po2(maxi(16384, bins.size())))
		stamp_buffer = rd.storage_buffer_create(stamp_capacity)
		bin_buffer = rd.storage_buffer_create(bin_capacity)
		var image := RDUniform.new()
		image.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		image.binding = 0
		image.add_id(atlas_texture)
		stamp_set = rd.uniform_set_create([image, _storage(1, stamp_buffer), _storage(2, bin_buffer)], shader, 0)
	rd.buffer_update(stamp_buffer, 0, data.size(), data)
	rd.buffer_update(bin_buffer, 0, bins.size(), bins)

## Each tile owns its pixels. Preserve insertion order for mixed compression and refill.
func _apply_pending_stamps(stamps: Array[Dictionary]) -> void:
	var bins: Dictionary[int, Array] = {}
	for i in stamps.size():
		var stamp := stamps[i]
		var center: Vector2 = stamp.uv * atlas_resolution
		var radius: Vector2 = stamp.radii * atlas_resolution
		var bounds: Rect2i = stamp.bounds
		var lo := Vector2i((center - radius).floor()).max(bounds.position)
		var hi := Vector2i((center + radius).ceil()).min(bounds.end - Vector2i.ONE)
		if lo.x > hi.x or lo.y > hi.y:
			continue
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
		_upload_stamps(_pack_stamps(stamps), words.to_byte_array())
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, pipeline)
		rd.compute_list_bind_uniform_set(list, stamp_set, 0)
		var weather := PackedFloat32Array([snowfall_offset, 0.0, 0.0, 0.0])
		rd.compute_list_set_push_constant(list, weather.to_byte_array(), 16)
		rd.compute_list_dispatch(list, 8, 8, bins.size())
		rd.compute_list_end()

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

## Queue one normalized stamp clipped to an exclusive pixel rectangle.
func request_region_stamp(uv: Vector2, radii: Vector2, value: float, operation: int, bounds: Rect2i) -> void:
	if radii.x <= 0 or radii.y <= 0 or value <= 0:
		return
	bounds = bounds.intersection(Rect2i(Vector2i.ZERO, Vector2i.ONE * atlas_resolution))
	if not bounds.has_area():
		return
	_stamps_mutex.lock()
	pending_stamps.append({&"uv": uv, &"radii": radii, &"value": value,
			&"operation": operation, &"bounds": bounds})
	_stamps_mutex.unlock()

## 48-byte std430 record with both reservation bounds, strength, operation and padding.
func _pack_stamps(stamps: Array[Dictionary]) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(stamps.size() * 48)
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
		offset += 48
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
	var slopes := slope_texture.texture_rd_rid
	slope_texture.texture_rd_rid = RID()
	for handle in [slopes, slope_pipeline, slope_shader, noise_uniform_set, stamp_set, smoothing_uniform_set, stamp_buffer, bin_buffer, tile_buffer,
			noise_image_rd, displayed_atlas_texture, atlas_texture, noise_pipeline,
			smoothing_pipeline, mipmap_pipeline, pipeline,
			noise_shader, smoothing_shader, mipmap_shader, shader]:
		if handle.is_valid():
			rd.free_rid(handle)
