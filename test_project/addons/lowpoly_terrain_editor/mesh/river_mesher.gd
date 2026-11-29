@tool
extends RefCounted
## River carving and water surface geometry.
##
## Rivers do two things: they carve a channel into the terrain (a per-vertex
## depth array, see compute_carve) and they emit a water body on top of it.
## Rivers whose footprints touch are merged into a single water body.
##
## Water never climbs: each river has a water level along its centre line
## (water_levels) that only goes down from each end. Where the drawn path
## crosses higher ground (a hill), the channel is cut through it at that
## level, with banks sloping at BANK_SLOPE, instead of the water following
## the hill up and over.

const Meta = preload("../core/terrain_meta.gd")
const GridMath = preload("../core/grid_math.gd")
const TerrainData = preload("../core/terrain_data.gd")
const TerrainSampler = preload("../core/terrain_sampler.gd")
const FeatureStyle = preload("../styles/feature_style.gd")
const MeshUtils = preload("mesh_utils.gd")

## Rise of a cut bank per metre (1 = 45 degrees) where a river crosses
## higher ground, and how far (m) from the water edge a bank may reach.
const BANK_SLOPE := 1.0
const MAX_BANK_REACH := 10.0
## Centre line points per window of changed_windows.
const WINDOW_POINTS := 8
## Blocks of the carve masks (carve_lines, WaterholeMesher.add_carve):
## 1 << BLOCK_SHIFT vertices per side.
const BLOCK_SHIFT := 3

## Water level along a river: its centre line resampled at the grid spacing
## {points: Array[Vector2], levels: PackedFloat32Array (level of each point,
## before Surface Drop), ground: PackedFloat32Array (uncarved ground there)}.
## From each end the level can only go down (running minimum of the ground)
## and the level is the higher of the two: on ground that only goes down it
## is the ground itself (as before), over a hill it stays at the height of
## the lower side (the channel is cut through), in a hollow lower than both
## ends it follows the ground. The drawing direction does not matter.
static func water_levels(heights: PackedFloat32Array, resolution: int, world_size: float, raw_points: Array) -> Dictionary:
	var spacing := world_size / maxf(float(resolution - 1), 1.0)
	var points := GridMath.resample_points(GridMath.dedupe_points(raw_points), spacing)
	var count := points.size()
	var ground := PackedFloat32Array()
	ground.resize(count)
	for i in count:
		ground[i] = TerrainSampler.uncarved_height_in(heights, resolution, world_size, points[i])
	var levels := PackedFloat32Array()
	levels.resize(count)
	var running := INF
	for i in count:
		running = minf(running, ground[i])
		levels[i] = running
	running = INF
	for i in range(count - 1, -1, -1):
		running = minf(running, ground[i])
		levels[i] = maxf(levels[i], running)
	return {"points": points, "levels": levels, "ground": ground}

## Carve depth per grid vertex (resolution^2 values, 0 where no river): the
## channel (Depth below the water level, smooth across the width) and, where
## the ground is higher than the water level, the cut through it.
static func compute_carve(terrain: Node3D) -> PackedFloat32Array:
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var carve := PackedFloat32Array()
	carve.resize(resolution * resolution)
	carve.fill(0.0)
	if resolution < 2:
		return carve
	carve_lines(terrain, carve, river_lines(terrain), Rect2i(0, 0, resolution, resolution))
	return carve

## The carving rivers of the terrain, each with its water level
## (water_levels): {points, levels, ground, width, depth}. Rivers with fewer
## than 2 points or no depth carve nothing and are left out.
static func river_lines(terrain: Node3D) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	if resolution < 2:
		return result
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS)
	for river_variant: Variant in terrain.get_meta(Meta.RIVERS, []):
		var river: Dictionary = FeatureStyle.migrate(river_variant, FeatureStyle.RIVER)
		var raw_points: Array = river.get("points", [])
		if raw_points.size() < 2:
			continue
		var raw_width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		var raw_depth: float = river.get("depth", Meta.DEFAULT_RIVER_DEPTH)
		var depth: float = maxf(raw_depth, 0.0)
		if depth <= 0.0:
			continue
		var line := water_levels(heights, resolution, world_size, raw_points)
		line["width"] = maxf(raw_width, 0.01)
		line["depth"] = depth
		result.append(line)
	return result

## Writes the river carve of `lines` (river_lines) into `carve`, only for the
## grid vertices in `window` (vertex x / z, end exclusive). The vertices there
## must be 0 first. A vertex gets the same value as from a whole-map pass:
## every segment that reaches it is applied (max of all of them).
## `mask` (optional, one byte per block of BLOCK x BLOCK vertices, rows of
## block_width(resolution)): only the vertices of the blocks set to 1.
static func carve_lines(terrain: Node3D, carve: PackedFloat32Array, lines: Array[Dictionary], window: Rect2i, mask := PackedByteArray()) -> void:
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	if resolution < 2:
		return
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS)
	var spacing := world_size / float(resolution - 1)
	var half := world_size * 0.5
	var window_x0 := maxi(window.position.x, 0)
	var window_z0 := maxi(window.position.y, 0)
	var window_x1 := mini(window.end.x, resolution) - 1
	var window_z1 := mini(window.end.y, resolution) - 1
	var masked := not mask.is_empty()
	var blocks_wide := block_width(resolution)

	for line in lines:
		var width: float = line["width"]
		var depth: float = line["depth"]
		var radius: float = width * 0.62
		var flat_radius: float = width * 0.5
		var points: Array[Vector2] = line["points"]
		var levels: PackedFloat32Array = line["levels"]
		var ground: PackedFloat32Array = line["ground"]

		for segment_index in range(points.size() - 1):
			var a: Vector2 = points[segment_index]
			var b: Vector2 = points[segment_index + 1]
			var level_a: float = levels[segment_index]
			var level_b: float = levels[segment_index + 1]
			# Higher ground than the water here: wider reach for the cut banks.
			var excess := maxf(maxf(ground[segment_index] - level_a, ground[segment_index + 1] - level_b), 0.0)
			var reach := minf(maxf(radius, flat_radius + excess / BANK_SLOPE + width * 0.5), flat_radius + MAX_BANK_REACH)
			var min_x := maxi(int(floorf((minf(a.x, b.x) - reach + half) / spacing)), window_x0)
			var max_x := mini(int(ceilf((maxf(a.x, b.x) + reach + half) / spacing)), window_x1)
			var min_z := maxi(int(floorf((minf(a.y, b.y) - reach + half) / spacing)), window_z0)
			var max_z := mini(int(ceilf((maxf(a.y, b.y) + reach + half) / spacing)), window_z1)
			if min_x > max_x or min_z > max_z:
				continue
			if masked and not _any_block(mask, blocks_wide, min_x, max_x, min_z, max_z):
				continue
			var ab := b - a
			var length_squared := ab.length_squared()
			var inverse_length := 1.0 / length_squared if length_squared > 0.000001 else 0.0

			for z in range(min_z, max_z + 1):
				var pz := float(z) * spacing - half
				var block_row := (z >> BLOCK_SHIFT) * blocks_wide
				for x in range(min_x, max_x + 1):
					if masked and mask[block_row + (x >> BLOCK_SHIFT)] == 0:
						continue
					# Inlined GridMath.distance_to_segment (hot loop).
					var point := Vector2(float(x) * spacing - half, pz)
					var t := clampf((point - a).dot(ab) * inverse_length, 0.0, 1.0)
					var distance := point.distance_to(a + ab * t)
					if distance >= reach:
						continue
					var factor := 0.0
					if distance < radius:
						factor = smoothstep(0.0, 1.0, 1.0 - distance / radius)
					var index := z * resolution + x
					# Bed: Depth below the water level in the channel, then
					# rising with the bank slope; never above the ground.
					var bed := lerpf(level_a, level_b, t) - depth * factor + BANK_SLOPE * maxf(distance - flat_radius, 0.0)
					carve[index] = maxf(carve[index], maxf(depth * factor, heights[index] - bed))

## Grid windows (Rect2i of vertices, end exclusive) whose river carve may
## differ between two states of the same rivers (river_lines before and
## after a height edit): around every centre line point whose level or
## ground changed, the two segments that touch it, out to the widest bank
## reach. A run of such points is cut every WINDOW_POINTS points (the next
## window starts on the last point of the one before, so no segment falls
## between two): a dip that lowers a long winding reach gives small windows
## along it, not one box over most of the map. Empty when nothing changed;
## null when the rivers themselves differ (points, width, depth: recompute
## the whole carve then).
static func changed_windows(terrain: Node3D, before: Array[Dictionary], after: Array[Dictionary]) -> Variant:
	if before.size() != after.size():
		return null
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var spacing := world_size / maxf(float(resolution - 1), 1.0)
	var half := world_size * 0.5
	var windows: Array[Rect2i] = []
	for river_index in after.size():
		var old_line: Dictionary = before[river_index]
		var new_line: Dictionary = after[river_index]
		if old_line["points"] != new_line["points"] or old_line["width"] != new_line["width"] or old_line["depth"] != new_line["depth"]:
			return null
		var old_levels: PackedFloat32Array = old_line["levels"]
		var new_levels: PackedFloat32Array = new_line["levels"]
		var old_ground: PackedFloat32Array = old_line["ground"]
		var new_ground: PackedFloat32Array = new_line["ground"]
		if old_levels == new_levels and old_ground == new_ground:
			continue
		var points: Array[Vector2] = new_line["points"]
		var width: float = new_line["width"]
		var reach := width * 0.5 + MAX_BANK_REACH + spacing
		# The points of the segments touching a changed point.
		var marked := PackedByteArray()
		marked.resize(points.size())
		for i in points.size():
			if old_levels[i] != new_levels[i] or old_ground[i] != new_ground[i]:
				for j in range(maxi(i - 1, 0), mini(i + 2, points.size())):
					marked[j] = 1
		var box := Rect2()
		var count := 0
		for i in points.size() + 1:
			var inside := i < points.size() and marked[i] == 1
			if inside:
				box = Rect2(points[i], Vector2.ZERO) if count == 0 else box.expand(points[i])
				count += 1
			if count > 0 and (not inside or count >= WINDOW_POINTS):
				windows.append(_grid_window(box.grow(reach), half, spacing, resolution))
				# A long run goes on from its last point (its next segment).
				count = 0
				if inside and i + 1 < points.size() and marked[i + 1] == 1:
					box = Rect2(points[i], Vector2.ZERO)
					count = 1
	return windows

## Blocks per row of a carve mask.
static func block_width(resolution: int) -> int:
	return (resolution + (1 << BLOCK_SHIFT) - 1) >> BLOCK_SHIFT

## True if a block of `mask` holding vertices x0..x1 / z0..z1 (inclusive) is set.
static func _any_block(mask: PackedByteArray, blocks_wide: int, x0: int, x1: int, z0: int, z1: int) -> bool:
	for bz in range(z0 >> BLOCK_SHIFT, (z1 >> BLOCK_SHIFT) + 1):
		var row := bz * blocks_wide
		for bx in range(x0 >> BLOCK_SHIFT, (x1 >> BLOCK_SHIFT) + 1):
			if mask[row + bx] != 0:
				return true
	return false

## Grid vertices covering `box` (terrain-local X/Z), end exclusive.
static func _grid_window(box: Rect2, half: float, spacing: float, resolution: int) -> Rect2i:
	var x0 := clampi(int(floorf((box.position.x + half) / spacing)), 0, resolution)
	var z0 := clampi(int(floorf((box.position.y + half) / spacing)), 0, resolution)
	var x1 := clampi(int(ceilf((box.end.x + half) / spacing)) + 1, 0, resolution)
	var z1 := clampi(int(ceilf((box.end.y + half) / spacing)) + 1, 0, resolution)
	return Rect2i(x0, z0, x1 - x0, z1 - z0)

## True if a river's channel or cut banks may reach `rect` (terrain-local
## X/Z): heights changed there can change that river's carve and level.
## Tested against each segment of the centre line (the bed follows it), not
## the river's bounding box: on a big map a winding river's box covers most
## of it, and every edit would recompute every river.
static func any_river_near(terrain: Node3D, rect: Rect2) -> bool:
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	# One cell more: the ground under a centre line point is read from the
	# grid vertices around it.
	var spacing := world_size / maxf(float(resolution - 1), 1.0)
	for river_variant: Variant in terrain.get_meta(Meta.RIVERS, []):
		var river: Dictionary = river_variant
		var points: Array = river.get("points", [])
		if points.is_empty():
			continue
		var river_width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		var area := rect.grow(river_width * 0.5 + MAX_BANK_REACH + 1.0 + spacing)
		var first_point: Vector2 = points[0]
		var bounds := Rect2(first_point, Vector2.ZERO)
		for point: Vector2 in points:
			bounds = bounds.expand(point)
		if not bounds.intersects(area, true):
			continue
		if points.size() == 1 and area.has_point(first_point):
			return true
		for i in points.size() - 1:
			var a: Vector2 = points[i]
			var b: Vector2 = points[i + 1]
			if _segment_touches(a, b, area):
				return true
	return false

## True if the segment a-b has a point inside (or on) `area` (Liang-Barsky).
static func _segment_touches(a: Vector2, b: Vector2, area: Rect2) -> bool:
	var d := b - a
	var t0 := 0.0
	var t1 := 1.0
	for axis in 2:
		var start := a[axis]
		var delta := d[axis]
		var low := area.position[axis]
		var high := area.end[axis]
		if absf(delta) < 0.000001:
			if start < low or start > high:
				return false
			continue
		var ta := (low - start) / delta
		var tb := (high - start) / delta
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
		if t0 > t1:
			return false
	return true

## Groups rivers into connected networks: two rivers are in the same network
## when their rasterized beds touch. Each group holds the rivers as stored, in
## network order.
static func group_connected(terrain: Node3D, rivers: Array) -> Array:
	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var spacing: float = world_size / maxf(float(resolution - 1), 1.0)
	# Every river read once (migrate() copies it): its points, width and a box
	# that holds all it can touch, so far-apart pairs are skipped at once.
	var lines: Array[Array] = []
	var widths := PackedFloat64Array()
	var bounds: Array[Rect2] = []
	for river_variant: Variant in rivers:
		var river: Dictionary = FeatureStyle.migrate(river_variant, FeatureStyle.RIVER)
		var points: Array = river.get("points", [])
		var width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		lines.append(points)
		widths.append(width)
		bounds.append(GridMath.polyline_bounds(points, absf(width) * 0.5 + spacing * 0.7 + 0.01))
	var touch := func(a: int, b: int) -> bool:
		if lines[a].size() < 2 or lines[b].size() < 2:
			return false
		# The rasterized footprints, not only the centre lines, touch.
		var touch_distance: float = widths[a] * 0.5 + widths[b] * 0.5 + spacing * 1.40
		return GridMath.polylines_within_distance(lines[a], lines[b], touch_distance)
	var groups: Array = []
	for indices in GridMath.connected_groups(bounds, touch):
		var group: Array = []
		for index in indices:
			group.append(rivers[index])
		groups.append(group)
	return groups

## Water body for a connected group of rivers, styled after the first one.
## Returns {vertices, normals, uvs, collision_vertices}.
static func build_water_union(terrain: Node3D, carve: PackedFloat32Array, rivers: Array) -> Dictionary:
	var state := water_begin(terrain, carve, rivers)
	water_step(state)
	return water_result(state)

## build_water_union() in slices, so a game can spread it over several frames
## (TerrainRuntime): state := water_begin() (water cells and levels), then
## water_step(state, budget) until it returns true (water tops, then the
## skirts), then water_result(state). Same output however it is sliced.
static func water_begin(terrain: Node3D, carve: PackedFloat32Array, rivers: Array) -> Dictionary:
	var vertices: Array[Vector3] = []
	var normals: Array[Vector3] = []
	var uvs: Array[Vector2] = []
	var uv2s: Array[Vector2] = []
	var flows: Array[Vector2] = []
	var collision_vertices: Array[Vector3] = []
	var state := {"vertices": vertices, "normals": normals, "uvs": uvs, "uv2s": uv2s, "flows": flows, "collision_vertices": collision_vertices,
		"cells": [], "phase": 0, "next": 0}
	if rivers.is_empty():
		return state

	var resolution: int = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size: float = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	if resolution < 2:
		return state

	var spacing := world_size / float(resolution - 1)
	var water_cells: Dictionary = {}
	var representative: Dictionary = FeatureStyle.migrate(rivers[0], FeatureStyle.RIVER)
	var surface_drop: float = representative.get("surface_drop", Meta.DEFAULT_RIVER_SURFACE_DROP)
	var feature_offset: float = Meta.get_float(terrain, Meta.FEATURE_Y_OFFSET, 0.0)
	var raw_tile_size: float = representative.get("tile_size", Meta.DEFAULT_RIVER_TILE_SIZE)
	var tile_size: float = maxf(raw_tile_size, 0.001)

	# Rasterize every river into one shared cell mask. A cell claimed by several
	# rivers is still emitted exactly once, eliminating the dark overlapping top
	# faces at confluences and crossings.
	for river_variant: Variant in rivers:
		var river: Dictionary = FeatureStyle.migrate(river_variant, FeatureStyle.RIVER)
		var raw_points: Array = river.get("points", [])
		if raw_points.size() < 2:
			continue
		var points := GridMath.dedupe_points(raw_points)
		if points.size() < 2:
			continue

		var raw_width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		var width: float = maxf(raw_width, 0.01)
		var inclusion_radius: float = width * 0.5 + spacing * 0.70
		var min_px: float = points[0].x
		var max_px: float = points[0].x
		var min_pz: float = points[0].y
		var max_pz: float = points[0].y
		for p in points:
			min_px = minf(min_px, p.x)
			max_px = maxf(max_px, p.x)
			min_pz = minf(min_pz, p.y)
			max_pz = maxf(max_pz, p.y)

		var min_grid := GridMath.local_to_grid(Vector2(min_px - inclusion_radius, min_pz - inclusion_radius), resolution, world_size)
		var max_grid := GridMath.local_to_grid(Vector2(max_px + inclusion_radius, max_pz + inclusion_radius), resolution, world_size)
		var min_cell_x := clampi(int(floorf(minf(min_grid.x, max_grid.x))) - 1, 0, resolution - 2)
		var max_cell_x := clampi(int(ceilf(maxf(min_grid.x, max_grid.x))) + 1, 0, resolution - 2)
		var min_cell_z := clampi(int(floorf(minf(min_grid.y, max_grid.y))) - 1, 0, resolution - 2)
		var max_cell_z := clampi(int(ceilf(maxf(min_grid.y, max_grid.y))) + 1, 0, resolution - 2)

		# A cell is water when its centre lies within inclusion_radius of the
		# polyline, i.e. of at least one segment. Only cells near each segment
		# are tested (instead of every cell of the river's bounding box against
		# every segment), then added in row order so the mesh is unchanged.
		var river_cells: Dictionary = {}
		for segment_index in range(points.size() - 1):
			var a: Vector2 = points[segment_index]
			var b: Vector2 = points[segment_index + 1]
			var seg_min := GridMath.local_to_grid(Vector2(minf(a.x, b.x) - inclusion_radius, minf(a.y, b.y) - inclusion_radius), resolution, world_size)
			var seg_max := GridMath.local_to_grid(Vector2(maxf(a.x, b.x) + inclusion_radius, maxf(a.y, b.y) + inclusion_radius), resolution, world_size)
			var seg_min_x := maxi(int(floorf(seg_min.x)) - 1, min_cell_x)
			var seg_max_x := mini(int(ceilf(seg_max.x)) + 1, max_cell_x)
			var seg_min_z := maxi(int(floorf(seg_min.y)) - 1, min_cell_z)
			var seg_max_z := mini(int(ceilf(seg_max.y)) + 1, max_cell_z)
			for z in range(seg_min_z, seg_max_z + 1):
				for x in range(seg_min_x, seg_max_x + 1):
					var cell := Vector2i(x, z)
					if river_cells.has(cell):
						continue
					var p00 := GridMath.grid_to_local(x, z, resolution, world_size)
					var p11 := GridMath.grid_to_local(x + 1, z + 1, resolution, world_size)
					var center := Vector2((p00.x + p11.x) * 0.5, (p00.z + p11.z) * 0.5)
					if GridMath.distance_to_segment(center, a, b) <= inclusion_radius and TerrainData.cell_active(terrain, x, z):
						river_cells[cell] = true

		var ordered: Array = river_cells.keys()
		ordered.sort_custom(func(p: Vector2i, q: Vector2i) -> bool:
			return p.y < q.y or (p.y == q.y and p.x < q.x)
		)
		for cell: Vector2i in ordered:
			water_cells[cell] = true

	# Hot loops below: read the terrain data once and sample each grid corner
	# once (same function and inputs, so the same heights).
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS)
	var corner_flows: Dictionary = {}
	var corner_levels := _corner_levels(heights, resolution, world_size, rivers, spacing, corner_flows)
	var surface_heights: Dictionary = {}
	var surface_at := func(x: int, z: int) -> Vector3:
		var corner := Vector2i(x, z)
		var cached: Variant = surface_heights.get(corner)
		if cached != null:
			return cached
		var p := GridMath.grid_to_local(x, z, resolution, world_size)
		# The ground, but never above the river's water level (no climbing).
		var level := TerrainSampler.uncarved_height_in(heights, resolution, world_size, Vector2(p.x, p.z))
		var nearest: Variant = corner_levels.get(corner)
		if nearest != null:
			var nearest_level: Vector2 = nearest
			level = minf(level, nearest_level.y)
		var top := Vector3(p.x, level - surface_drop + feature_offset, p.z)
		surface_heights[corner] = top
		return top

	# River bed height (with carving) at a grid corner, sampled once per corner.
	var bed_heights: Dictionary = {}
	var bed_at := func(x: int, z: int) -> float:
		var corner := Vector2i(x, z)
		var cached: Variant = bed_heights.get(corner)
		if cached != null:
			return cached
		var p := GridMath.grid_to_local(x, z, resolution, world_size)
		var bed := TerrainSampler.effective_height_in(heights, carve, resolution, world_size, Vector2(p.x, p.z)) + 0.01
		bed_heights[corner] = bed
		return bed

	state.merge({"cells": water_cells.keys(), "water_cells": water_cells, "surface_at": surface_at, "bed_at": bed_at,
		"corner_flows": corner_flows, "tile_size": tile_size}, true)
	return state

## Builds the next water cells of water_begin()'s state: every water top
## first, then the skirts. `budget_usec` > 0 stops after about that long
## (0 = all). True when everything is built.
static func water_step(state: Dictionary, budget_usec: int = 0) -> bool:
	var cells: Array = state["cells"]
	var phase: int = state["phase"]
	var next: int = state["next"]
	if phase >= 2 or cells.is_empty():
		return true
	var start := Time.get_ticks_usec()
	var vertices: Array[Vector3] = state["vertices"]
	var normals: Array[Vector3] = state["normals"]
	var uvs: Array[Vector2] = state["uvs"]
	var uv2s: Array[Vector2] = state["uv2s"]
	var flows: Array[Vector2] = state["flows"]
	var corner_flows: Dictionary = state["corner_flows"]
	var collision_vertices: Array[Vector3] = state["collision_vertices"]
	var surface_at: Callable = state["surface_at"]
	var water_cells: Dictionary = state["water_cells"]
	var bed_at: Callable = state["bed_at"]
	var tile_size: float = state["tile_size"]
	var first := true
	while phase < 2:
		if next >= cells.size():
			phase += 1
			next = 0
			continue
		if budget_usec > 0 and not first and (next & 63) == 0 and Time.get_ticks_usec() - start >= budget_usec:
			break
		first = false
		var cell: Vector2i = cells[next]
		next += 1
		if phase == 0:
			var x: int = cell.x
			var z: int = cell.y
			var a: Vector3 = surface_at.call(x, z)
			var b: Vector3 = surface_at.call(x + 1, z)
			var c: Vector3 = surface_at.call(x + 1, z + 1)
			var d: Vector3 = surface_at.call(x, z + 1)
			var uv_a := Vector2(a.x / tile_size, a.z / tile_size)
			var uv_b := Vector2(b.x / tile_size, b.z / tile_size)
			var uv_c := Vector2(c.x / tile_size, c.z / tile_size)
			var uv_d := Vector2(d.x / tile_size, d.z / tile_size)
			# Water depth over the bed at each corner (UV2.x, metres; UV2.y = 1:
			# known), for the water shader's shallow / deep look.
			var bed_a: float = bed_at.call(x, z)
			var bed_b: float = bed_at.call(x + 1, z)
			var bed_c: float = bed_at.call(x + 1, z + 1)
			var bed_d: float = bed_at.call(x, z + 1)
			var depth_a := Vector2(maxf(a.y - bed_a, 0.0), 1.0)
			var depth_b := Vector2(maxf(b.y - bed_b, 0.0), 1.0)
			var depth_c := Vector2(maxf(c.y - bed_c, 0.0), 1.0)
			var depth_d := Vector2(maxf(d.y - bed_d, 0.0), 1.0)
			# The current at each corner (CUSTOM0: downstream direction x
			# strength, 0..1), for the water shader's flowing ripples.
			var flow_a: Vector2 = corner_flows.get(Vector2i(x, z), Vector2.ZERO)
			var flow_b: Vector2 = corner_flows.get(Vector2i(x + 1, z), Vector2.ZERO)
			var flow_c: Vector2 = corner_flows.get(Vector2i(x + 1, z + 1), Vector2.ZERO)
			var flow_d: Vector2 = corner_flows.get(Vector2i(x, z + 1), Vector2.ZERO)
			MeshUtils.add_upward_triangle_uv2(vertices, normals, uvs, uv2s, a, b, c, uv_a, uv_b, uv_c, depth_a, depth_b, depth_c,
				flows, flow_a, flow_b, flow_c)
			MeshUtils.add_upward_triangle_uv2(vertices, normals, uvs, uv2s, a, c, d, uv_a, uv_c, uv_d, depth_a, depth_c, depth_d,
				flows, flow_a, flow_c, flow_d)
			MeshUtils.add_upward_triangle(collision_vertices, [], a, b, c)
			MeshUtils.add_upward_triangle(collision_vertices, [], a, c, d)
		else:
			# Only the outer boundary of the complete union receives skirts.
			# Internal river/river borders disappear, so intersections read as
			# one continuous body.
			for direction: Vector2i in [Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)]:
				_add_boundary_skirt(water_cells, cell.x, cell.y, direction, surface_at, bed_at, vertices, normals, uvs, tile_size)
			# The skirts: the shore (depth 0, still water).
			while uv2s.size() < vertices.size():
				uv2s.append(Vector2(0.0, 1.0))
			while flows.size() < vertices.size():
				flows.append(Vector2.ZERO)
	state["phase"] = phase
	state["next"] = next
	return phase >= 2

## {vertices, normals, uvs, uv2s, flows, collision_vertices} of a finished
## water_step() state. uv2s: (water depth in metres, 1) per vertex; flows:
## the current (downstream direction x strength 0..1, X / Z) per vertex.
static func water_result(state: Dictionary) -> Dictionary:
	return {"vertices": state["vertices"], "normals": state["normals"], "uvs": state["uvs"], "uv2s": state["uv2s"],
		"flows": state["flows"], "collision_vertices": state["collision_vertices"]}

## Water level of the nearest river centre line at each grid corner near the
## rivers: {Vector2i corner: Vector2(distance, level)} (see water_levels).
## `flows` gets the current there: {corner: Vector2} downstream (the way the
## level goes down; along the points when level), strongest mid-river and
## where the river drops, weak at the banks (length 0..1).
static func _corner_levels(heights: PackedFloat32Array, resolution: int, world_size: float, rivers: Array, spacing: float,
		flows: Dictionary = {}) -> Dictionary:
	var nearest: Dictionary = {}
	var half := world_size * 0.5
	for river_variant: Variant in rivers:
		var river: Dictionary = FeatureStyle.migrate(river_variant, FeatureStyle.RIVER)
		var raw_points: Array = river.get("points", [])
		if raw_points.size() < 2:
			continue
		# Corners of the water cells (centre within width / 2 + 0.7 cell).
		var raw_width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		var reach: float = maxf(raw_width, 0.01) * 0.5 + spacing * 1.5
		var line := water_levels(heights, resolution, world_size, raw_points)
		var points: Array[Vector2] = line["points"]
		var levels: PackedFloat32Array = line["levels"]
		var half_width := maxf(raw_width, 0.01) * 0.5
		var downhill := _downhill_signs(levels)
		for i in range(points.size() - 1):
			var a: Vector2 = points[i]
			var ab: Vector2 = points[i + 1] - a
			var length_squared := ab.length_squared()
			var inverse_length := 1.0 / length_squared if length_squared > 0.000001 else 0.0
			var drop := levels[i] - levels[i + 1]
			var downstream := downhill[i] * ab.normalized()
			var slope_boost := clampf(0.6 + absf(drop) * sqrt(inverse_length) * 40.0, 0.6, 1.0)
			var min_x := clampi(int(floorf((minf(a.x, a.x + ab.x) - reach + half) / spacing)), 0, resolution - 1)
			var max_x := clampi(int(ceilf((maxf(a.x, a.x + ab.x) + reach + half) / spacing)), 0, resolution - 1)
			var min_z := clampi(int(floorf((minf(a.y, a.y + ab.y) - reach + half) / spacing)), 0, resolution - 1)
			var max_z := clampi(int(ceilf((maxf(a.y, a.y + ab.y) + reach + half) / spacing)), 0, resolution - 1)
			for z in range(min_z, max_z + 1):
				for x in range(min_x, max_x + 1):
					var point := Vector2(float(x) * spacing - half, float(z) * spacing - half)
					var t := clampf((point - a).dot(ab) * inverse_length, 0.0, 1.0)
					var distance := point.distance_to(a + ab * t)
					var corner := Vector2i(x, z)
					var previous: Variant = nearest.get(corner)
					if previous != null:
						var previous_nearest: Vector2 = previous
						if not (distance < previous_nearest.x):
							continue
					nearest[corner] = Vector2(distance, lerpf(levels[i], levels[i + 1], t))
					var across := distance / half_width
					flows[corner] = downstream * clampf(1.0 - across * across, 0.15, 1.0) * slope_boost
	return nearest

## Which way each segment of a water_levels() line flows: 1 along the
## points, -1 against, from the level drop; a level stretch takes the way of
## the nearest segment that drops (all level: along the points).
static func _downhill_signs(levels: PackedFloat32Array) -> PackedFloat32Array:
	var count := maxi(levels.size() - 1, 0)
	var signs := PackedFloat32Array()
	signs.resize(count)
	var gap := PackedInt32Array()
	gap.resize(count)
	var last := 0.0
	var since := 1 << 30
	for i in count:
		var drop := levels[i] - levels[i + 1]
		if absf(drop) > 0.0005:
			last = signf(drop)
			since = 0
		else:
			since += 1
		signs[i] = last
		gap[i] = since
	last = 0.0
	since = 1 << 30
	for i in range(count - 1, -1, -1):
		var drop := levels[i] - levels[i + 1]
		if absf(drop) > 0.0005:
			last = signf(drop)
			since = 0
		else:
			since += 1
		if since < gap[i] or signs[i] == 0.0:
			signs[i] = last
		if signs[i] == 0.0:
			signs[i] = 1.0
	return signs

## Closes an exposed water edge down to the carved river bed, so the water
## reads as a body at the banks and stroke tips instead of a paper-thin plane.
## `surface_at(x, z)` gives the water surface point of a grid corner and
## `bed_at(x, z)` the river bed height there (see build_water_union).
static func _add_boundary_skirt(water_cells: Dictionary, x: int, z: int, direction: Vector2i, surface_at: Callable, bed_at: Callable, vertices: Array, normals: Array, uvs: Array, tile_size: float) -> void:
	if water_cells.has(Vector2i(x, z) + direction):
		return

	# Corners of the exposed edge, in winding order, and the outward normal.
	var corner_a: Vector2i
	var corner_b: Vector2i
	var outward: Vector3
	if direction == Vector2i(-1, 0):
		corner_a = Vector2i(x, z + 1)
		corner_b = Vector2i(x, z)
		outward = Vector3.LEFT
	elif direction == Vector2i(1, 0):
		corner_a = Vector2i(x + 1, z)
		corner_b = Vector2i(x + 1, z + 1)
		outward = Vector3.RIGHT
	elif direction == Vector2i(0, -1):
		corner_a = Vector2i(x, z)
		corner_b = Vector2i(x + 1, z)
		outward = Vector3.FORWARD
	else:
		corner_a = Vector2i(x + 1, z + 1)
		corner_b = Vector2i(x, z + 1)
		outward = Vector3.BACK

	var top_a: Vector3 = surface_at.call(corner_a.x, corner_a.y)
	var top_b: Vector3 = surface_at.call(corner_b.x, corner_b.y)
	var bed_y_a: float = bed_at.call(corner_a.x, corner_a.y)
	var bed_a := Vector3(top_a.x, bed_y_a, top_a.z)
	var bed_y_b: float = bed_at.call(corner_b.x, corner_b.y)
	var bed_b := Vector3(top_b.x, bed_y_b, top_b.z)
	# Never let the skirt invert on shallow bank corners.
	bed_a.y = minf(bed_a.y, top_a.y - 0.015)
	bed_b.y = minf(bed_b.y, top_b.y - 0.015)

	var u0: float = 0.0
	var u1: float = top_a.distance_to(top_b) / maxf(tile_size, 0.001)
	var v0: float = 0.0
	var v1a: float = absf(top_a.y - bed_a.y) / maxf(tile_size, 0.001)
	var v1b: float = absf(top_b.y - bed_b.y) / maxf(tile_size, 0.001)
	MeshUtils.add_oriented_triangle_uv(vertices, normals, uvs, top_a, bed_b, top_b, outward, Vector2(u0, v0), Vector2(u1, v1b), Vector2(u1, v0))
	MeshUtils.add_oriented_triangle_uv(vertices, normals, uvs, top_a, bed_a, bed_b, outward, Vector2(u0, v0), Vector2(u0, v1a), Vector2(u1, v1b))
