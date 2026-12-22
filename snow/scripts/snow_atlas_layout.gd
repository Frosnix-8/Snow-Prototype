extends RefCounted
## Packs surface rectangles into a shared texture.
## The resulting pixel rectangles must agree with the UVs used for both stamps and display.

## Startup-only packing. Keys are surfaces, values are exclusive-end pixel rectangles.

## Plan a whole entering scene before any surface binds a material. Already live
## rectangles are immutable because moving them would relocate existing footprints.
static func plan(surfaces: Array, side: int) -> Dictionary:
	var atlas := Rect2i(Vector2i.ZERO, Vector2i.ONE * side)
	var free: Array[Rect2i] = [atlas]
	var placed := {}
	var protected_sizes := {}
	var flexible_sizes := {}
	for body in surfaces:
		if body.texels_per_square_metre == 0.0 or body.layout_planned:
			var fixed: Rect2i = body.pixels
			if fixed.size == Vector2i.ZERO:
				fixed = atlas
			if not fixed.has_area() or not atlas.encloses(fixed):
				return {}
			for other: Rect2i in placed.values():
				if other.intersects(fixed):
					return {}
			placed[body] = fixed
			_cut(free, fixed)
			continue
		# Square texels preserve the physical aspect ratio before pixel rounding.
		if body.texels_per_square_metre < 0:
			return {}
		var size: Vector2 = body.metres * sqrt(body.texels_per_square_metre)
		if not size.is_finite() or size.x <= 0 or size.y <= 0:
			return {}
		if body.protect_density:
			protected_sizes[body] = size
		else:
			flexible_sizes[body] = size
	if not _pack(protected_sizes, free, placed, 1.0):
		return {}
	if flexible_sizes.is_empty():
		return placed
	# Try full density first. Binary search only on overflow, retaining the best
	# successful placement because rectangle packing is heuristic.
	var best := {}
	var low := 0.0
	var high := 1.0
	for attempt in 18:
		var factor := 1.0 if attempt == 0 else (low + high) * 0.5
		var trial := placed.duplicate()
		if _pack(flexible_sizes, free.duplicate(), trial, factor):
			best = trial
			low = factor
			if attempt == 0:
				break
		else:
			high = factor
	if best.is_empty():
		# Even the smallest positive reservation must occupy a real texel.
		_pack(flexible_sizes, free, placed, 0.0)
		return placed
	return best

## Longest sides first. Prefer the free rectangle with least wasted area.
## Round up so an unscaled request always gets at least its requested density.
static func _pack(sizes: Dictionary, free: Array[Rect2i], placed: Dictionary, factor: float) -> bool:
	var order := sizes.keys()
	order.sort_custom(func(a, b): return maxf(sizes[a].x, sizes[a].y) > maxf(sizes[b].x, sizes[b].y))
	for body in order:
		var request: Vector2 = (sizes[body] * factor).ceil().max(Vector2.ONE)
		var choice := Rect2i()
		for slot in free:
			if slot.size.x >= request.x and slot.size.y >= request.y:
				if not choice.has_area() or slot.get_area() < choice.get_area():
					choice = slot
		if not choice.has_area():
			return false
		var rect := Rect2i(choice.position, Vector2i(request))
		_cut(free, rect)
		placed[body] = rect
	return true

## Subtract a reservation from every maximal empty rectangle. The remaining
## strips may overlap each other, allowing either horizontal or vertical packing.
static func _cut(free: Array[Rect2i], used: Rect2i) -> void:
	var strips: Array[Rect2i] = []
	for slot in free:
		if not slot.intersects(used):
			strips.append(slot)
			continue
		if used.position.x > slot.position.x:
			strips.append(Rect2i(slot.position, Vector2i(used.position.x - slot.position.x, slot.size.y)))
		if used.position.y > slot.position.y:
			strips.append(Rect2i(slot.position, Vector2i(slot.size.x, used.position.y - slot.position.y)))
		if used.end.x < slot.end.x:
			strips.append(Rect2i(used.end.x, slot.position.y, slot.end.x - used.end.x, slot.size.y))
		if used.end.y < slot.end.y:
			strips.append(Rect2i(slot.position.x, used.end.y, slot.size.x, slot.end.y - used.end.y))
	free.clear()
	for strip in strips:
		var redundant := false
		for other in strips:
			if strip != other and other.encloses(strip):
				redundant = true
				break
		if not redundant and not free.has(strip):
			free.append(strip)
