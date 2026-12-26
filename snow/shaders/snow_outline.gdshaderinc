// Outline of a snow field with rounded corners. scripts/snow_outline.gd holds the same math for the collision. Change
// both together, or players walk on snow that is not drawn.
// "place" is measured from the middle of the field and "metres" is the size of the field, both in metres.

// Width of the edge that slopes down to the base of a field with rounded corners, in metres.
const float SNOW_EDGE_M = 0.5;

// Metres from a place to the outline. Positive inside.
float snow_outline_distance(vec2 place, vec2 metres, float radius) {
	vec2 beyond = abs(place) - metres * 0.5 + radius;
	return radius - length(max(beyond, 0.0)) - min(max(beyond.x, beyond.y), 0.0);
}

// Share of its height that the snow keeps: 1 inside and 0 on the outline and beyond it.
float snow_outline_share(vec2 place, vec2 metres, float radius) {
	return clamp(snow_outline_distance(place, metres, radius) / SNOW_EDGE_M, 0.0, 1.0);
}

// The nearest place on the field. It only moves places in a corner, beyond its arc.
vec2 snow_inside_outline(vec2 place, vec2 metres, float radius) {
	vec2 beyond = max(abs(place) - metres * 0.5 + radius, 0.0);
	float away = length(beyond);
	if (away <= radius) {
		return place;
	}
	return sign(place) * (abs(place) - beyond * (1.0 - radius / away));
}
