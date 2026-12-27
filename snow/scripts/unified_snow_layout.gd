@tool
@abstract
extends "snow_surface.gd"
## Unified snow, layer 1 of 6. Size, atlas reservation, coordinates, baked lightmap and editor preview.
##
## The layers extend each other in this order: layout, weather, collision, stamps, patches, density, and finally
## [code]unified_snow.gd[/code], the only script to attach to a node. A layer may only rely on the ones before it.

## Startup planner shared by the entering surfaces.
const Layout = preload("snow_atlas_layout.gd")
## Shape of rounded corners.
const Outline = preload("snow_outline.gd")
## Group populated before the first child becomes ready, including nested siblings.
const LAYOUT_GROUP := &"_unified_snow_atlas"

## Local X/Z dimensions in metres, snapped to whole collision cells.
@export var metres := Vector2(96, 96):
	set(value):
		metres = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
			_update_editor_mesh()
			_print_editor_texture_resolution()
## Uniform spacing of collision samples in metres.
@export var spacing := 0.25:
	set(value):
		spacing = value
		if Engine.is_editor_hint() and is_node_ready():
			metres = _grid_size()
## Height of the flat lightmap surface above the ground origin, used in the editor.
@export_range(0.0, SNOW_MAX_HEIGHT, 0.01, "suffix:m") var lightmap_height := 1.0:
	set(value):
		lightmap_height = clampf(value, 0.0, SNOW_MAX_HEIGHT)
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_mesh()
## Adds ambient fill to the gameplay snow when this field has a baked lightmap.
@export_range(0.0, 1.0, 0.01) var baked_ambient_fill := 0.0
## Requested texels per square metre. 1600 gives 40 samples per metre on each axis.
## Zero keeps the rectangle saved in pixels.
@export_range(0, 1000, 0.0001, "or_greater", "suffix:texels/m²") var texels_per_square_metre := 0.0:
	set(value):
		texels_per_square_metre = value
		if Engine.is_editor_hint() and is_node_ready():
			_print_editor_texture_resolution()
## Compatibility alias for older saved scenes and scripts using linear density.
var texels_per_metre: float:
	get:
		return sqrt(texels_per_square_metre)
	set(value):
		texels_per_square_metre = value * value
## Preserve this request on overflow. Multiple bodies may be protected.
@export var protect_density := false
## Resolved rectangle. Older scenes with zero density can still specify a fixed reservation.
@export_storage var pixels := Rect2i()
## Force the outer row of vertices and collision samples to the base plane.
@export var snap_border := false
## Radius of the four corners in metres, up to half the shorter side. 0 leaves the field a rectangle. Above 0, the
## whole edge also slopes down to the base plane, over half a metre.
@export_range(0.0, 40.0, 0.1, "or_greater", "suffix:m") var corner_radius := 0.0:
	set(value):
		corner_radius = value
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_mesh()
## Source shader parameters are copied once, including custom art settings.
@export var source_material: ShaderMaterial = preload("../snow meshes/snow-shader-material.tres"):
	set(value):
		source_material = value
		if Engine.is_editor_hint() and is_node_ready():
			_update_editor_material()

## Dimensions in intervals. The shared grid includes one extra row and column.
var cells: Vector2i
## Atlas origin and span in normalized UV coordinates.
var region: Rect2
## Live source material shared by all leaves with the same appearance.
var material: ShaderMaterial
## Lock reservations once assigned so later spawns cannot move live snow.
var layout_planned := false
## Actual texels per square metre after fitting and integer rounding.
var effective_density := 0.0
## Failed reservations never submit stamps to another body's pixels.
var allocation_failed := false
## Preview plane, editor only.
var editor_plane: PlaneMesh
## Lightmap this field was baked into. Invalid without a bake.
var lightmap_instance: RID
## Position and size of the bake inside its lightmap texture, in UV.
var lightmap_rect: Rect2
## Layer of the lightmap texture array.
var lightmap_slice: int

## Snap the size, then join the group that plans the atlas. This runs before any sibling is ready, so the first
## field to become ready sees the final size of all of them.
func _enter_tree() -> void:
	metres = _grid_size()
	if not Engine.is_editor_hint():
		add_to_group(LAYOUT_GROUP)

#region Size and coordinates

## Snap physical size to valid sample spacing.
func _grid_size() -> Vector2:
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0:
		return metres
	return (metres / spacing).round().max(Vector2.ONE) * spacing

## Half the field size, used by SnowSurfaceManager queries.
func half_extents() -> Vector2:
	return metres * 0.5

## Map world X/Z to the entire body, independent of the current render tree.
func world_to_surface_uv(world_position: Vector3) -> Vector2:
	var point := to_local(world_position)
	return Vector2(point.x, point.z) / metres + Vector2.ONE * 0.5

## Transform that lays a level mesh of this field onto its sloping ground.
func ground_shear() -> Transform3D:
	return Transform3D(Vector3(1.0, x_axis_shear, 0.0), Vector3.UP, Vector3(0.0, z_axis_shear, 1.0), Vector3.ZERO)

## Convert body UV to normalized texture coordinates.
func local_to_atlas_uv(local_uv: Vector2) -> Vector2:
	return region.position + local_uv * region.size

#endregion

#region Atlas reservation

## Claim this field's rectangle and derive its grid. Returns false when the field cannot work.
func _reserve_region() -> bool:
	var side := SnowComputeManager.atlas_resolution
	if not layout_planned:
		_plan_layout(side)
	if allocation_failed:
		return false
	for other in SnowSurfaceManager.surfaces:
		if other.get_script() != get_script() or pixels.intersects(other.pixels):
			push_error("Snow rectangle overlaps another surface")
			return false
	if spacing <= 0 or metres.x <= 0 or metres.y <= 0 or not (metres / spacing).is_equal_approx((metres / spacing).round()):
		push_error("Snow dimensions must be positive multiples of spacing")
		return false
	cells = Vector2i((metres / spacing).round())
	region = Rect2(Vector2(pixels.position) / side, Vector2(pixels.size) / side)
	return true

## Assign reservations together. Runtime additions use the unoccupied space.
func _plan_layout(side: int) -> void:
	var bodies := get_tree().get_nodes_in_group(LAYOUT_GROUP)
	var layout := Layout.plan(bodies, side)
	for body in bodies:
		if body.layout_planned:
			continue
		body.layout_planned = true
		if not layout.has(body):
			body.allocation_failed = true
			body.remove_from_group(LAYOUT_GROUP)
			push_error("Cannot fit snow surface %s in %d atlas. Check protected densities and fixed rectangles." % [body.get_path(), side])
			continue
		body.pixels = layout[body]
		body.effective_density = float(body.pixels.get_area()) / (body.metres.x * body.metres.y)
		if body.effective_density + 0.00001 < body.texels_per_square_metre:
			push_warning("Snow %s reduced from %s to %s texels/m²" % [body.get_path(), body.texels_per_square_metre, body.effective_density])

#endregion

#region Baked lightmap

## Find the saved assignment for the editor mesh in the enclosing bake scopes.
func _find_baked_lightmap() -> void:
	var scope: Node = self
	while scope != null:
		for child in scope.get_children():
			var gi := child as LightmapGI
			if gi == null or gi.light_data == null:
				continue
			# Godot serializes each user as path, atlas rectangle, slice and sub-instance.
			var users: Array = gi.light_data.get("user_data")
			var mesh_path := gi.get_path_to(snow_mesh)
			for index in range(0, users.size(), 4):
				if users[index] != mesh_path or users[index + 3] != -1:
					continue
				var baked_plane := PlaneMesh.new()
				baked_plane.size = metres
				baked_plane.add_uv2 = true
				# PlaneMesh's first corner has UV (1, 1). Its UV2 includes bake padding.
				var uv2: PackedVector2Array = baked_plane.get_mesh_arrays()[Mesh.ARRAY_TEX_UV2]
				lightmap_instance = gi.get_instance()
				lightmap_rect = Rect2(users[index + 1])
				lightmap_rect.size *= uv2[0]
				lightmap_slice = users[index + 2]
				return
		scope = scope.get_parent()

#endregion

#region Editor preview

## Build the lightmap surface in geometry so the baker sees the selected height.
func _update_editor_mesh() -> void:
	var size := Vector2(maxf(metres.x, 0.001), maxf(metres.y, 0.001))
	if editor_plane == null:
		editor_plane = PlaneMesh.new()
		editor_plane.add_uv2 = true
		snow_mesh.mesh = editor_plane
		snow_mesh.gi_mode = GeometryInstance3D.GI_MODE_STATIC
		snow_mesh.set_instance_shader_parameter("patch_extent", Vector2.ONE)
		_update_editor_material()
	editor_plane.size = size
	editor_plane.center_offset.y = lightmap_height
	snow_mesh.mesh = editor_plane if corner_radius <= 0.0 else _round_editor_plane()
	snow_mesh.custom_aabb = AABB(
		Vector3(-size.x * 0.5, lightmap_height, -size.y * 0.5),
		Vector3(size.x, 0, size.y)
	)
	snow_mesh.transform = ground_shear()
	snow_mesh.set_instance_shader_parameter("preview_compression", 1.0 - lightmap_height / SNOW_MAX_HEIGHT)
	snow_mesh.set_instance_shader_parameter("detail_repeats", size / TILE_SIZE)

## [member editor_plane] without its corners, so that the baker lets light through where no snow lies. Every place keeps the
## lightmap coordinate that it has on the whole plane, because the game reads the lightmap as if the corners were there.
func _round_editor_plane() -> ArrayMesh:
	var plane := editor_plane.get_mesh_arrays()
	var first: Vector3 = plane[Mesh.ARRAY_VERTEX][0]
	var last: Vector3 = plane[Mesh.ARRAY_VERTEX][-1]
	# The first corner of a PlaneMesh lies at +X and +Z and has the texture coordinate (1, 1).
	var first_uv2: Vector2 = plane[Mesh.ARRAY_TEX_UV2][0]
	var last_uv2: Vector2 = plane[Mesh.ARRAY_TEX_UV2][-1]
	var outline := Outline.polygon(editor_plane.size, Outline.usable_radius(editor_plane.size, corner_radius))
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	tool.set_normal(Vector3.UP)
	tool.set_tangent(Plane(1, 0, 0, 1))
	for place in outline:
		var share := (place - Vector2(first.x, first.z)) / Vector2(last.x - first.x, last.z - first.z)
		tool.set_uv(Vector2.ONE - share)
		tool.set_uv2(first_uv2 + share * (last_uv2 - first_uv2))
		tool.add_vertex(Vector3(place.x, first.y, place.y))
	for corner in range(1, outline.size() - 1):
		tool.add_index(0)
		tool.add_index(corner)
		tool.add_index(corner + 1)
	tool.set_material(editor_plane.material)
	var mesh := tool.commit()
	mesh.lightmap_size_hint = editor_plane.lightmap_size_hint
	return mesh

## Apply the preview material.
func _update_editor_material() -> void:
	editor_plane.material = source_material
	if snow_mesh.mesh is ArrayMesh:
		snow_mesh.mesh.surface_set_material(0, source_material)

## Preview the same atlas packing used at startup, without reserving any pixels.
func _print_editor_texture_resolution() -> void:
	if not is_inside_tree():
		return
	var scene := get_tree().edited_scene_root
	var bodies: Array[Node] = [self]
	var tile_name := String(name)
	if scene != null and (scene == self or scene.is_ancestor_of(self)):
		bodies = scene.find_children("*", "", true, false).filter(
			func(body: Node) -> bool: return body.has_method("_print_editor_texture_resolution"))
		if scene.has_method("_print_editor_texture_resolution"):
			bodies.push_front(scene)
		if scene != self:
			tile_name = String(scene.get_path_to(self))
	var side := 4096 if ProjectSettings.get_setting("snow/atlas_resolution", 2048) == 4096 else 2048
	var layout := Layout.plan(bodies, side)
	if not layout.has(self):
		print("[SNOW] %s: tile texture 0 × 0 px (no region fits in the %d × %d atlas)." %
			[tile_name, side, side])
		return
	var rect: Rect2i = layout[self]
	print("[SNOW] %s: tile texture %d × %d px in the %d × %d atlas (editor preview), %s" %
		[tile_name, rect.size.x, rect.size.y, side, side, _describe_mesh(rect.size)])

## Describe the mesh and texture density for the editor message. Implemented by the patches layer.
@abstract func _describe_mesh(texture_size: Vector2i) -> String

#endregion
