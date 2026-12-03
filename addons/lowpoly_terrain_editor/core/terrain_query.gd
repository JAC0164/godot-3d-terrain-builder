@tool
class_name LowpolyTerrainQuery
extends RefCounted
## Questions about the ground of a Lowpoly terrain: height, facet normal,
## ground style, ray hit, river water level, without physics. Answers match the drawn triangles
## exactly (each cell split along its (0,0)-(1,1) diagonal, river beds
## carved). Positions are global.
##
## Made from a copy of the terrain data (LowpolyTerrainRuntime.get_query()):
## once made it never touches the scene, so it can be used from a worker
## thread. It does not follow later edits: ask the runtime for a new one.
## The copy is a plain memory copy of the arrays (a few ms on a 1 024 map),
## the river carve is applied when asked.
## Outside the map or over an empty cell, heights are NAN (is_nan()).
##
## The terrain may be moved, turned around Y and scaled; not tilted.

const Meta = preload("terrain_meta.gd")
const GridMath = preload("grid_math.gd")
const TerrainSampler = preload("terrain_sampler.gd")
const FeatureStyle = preload("../styles/feature_style.gd")
const RiverMesher = preload("../mesh/river_mesher.gd")
## Side (cells) of the blocks that index the river segments.
const WATER_BLOCK := 8

var _resolution := 0
var _world_size := 0.0
var _spacing := 1.0
var _half := 0.0
## Sculpted level of each grid vertex (drawn height = level - carve + top offset).
var _heights := PackedFloat32Array()
## River / waterhole carve per vertex, empty = none (_carved false).
var _carve := PackedFloat32Array()
var _carved := false
var _top_offset := 0.0
## Cell flags (1 = ground), empty = every cell.
var _active := PackedByteArray()
var _styles := PackedInt32Array()
## Palette style id -> its biome ground style name ("" = a custom style).
var _style_names: Array[StringName] = []
var _transform := Transform3D.IDENTITY
var _inverse := Transform3D.IDENTITY
var _normal_basis := Basis.IDENTITY
var _local_range := Vector2.ZERO
## _local_range is found on the first get_height_range() (a pass over every
## vertex: not paid by games that never ask).
var _range_ready := false
## The rivers (copied) and what get_water_level() needs, made on its first
## call: per river {raw, inclusion, points, levels, reach}, the segments by
## block (Vector2i -> PackedInt32Array of river, segment pairs, in order).
var _rivers: Array = []
var _feature_offset := 0.0
var _water_ready := false
var _water_lines: Array[Dictionary] = []
var _water_drop := 0.0
var _cell_buckets: Dictionary = {}
var _level_buckets: Dictionary = {}

## A query over `terrain`'s current data. `carve`: the river / waterhole
## carve (TerrainBuilder.get_river_carve), empty = none.
static func from_terrain(terrain: Node3D, carve: PackedFloat32Array = PackedFloat32Array()) -> LowpolyTerrainQuery:
	var query := LowpolyTerrainQuery.new()
	query._resolution = Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	query._world_size = Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	query._spacing = query._world_size / float(maxi(query._resolution - 1, 1))
	query._half = query._world_size * 0.5
	# duplicate(): packed arrays are shared by reference and the edits write
	# into the terrain's ones. The carve is not copied: TerrainBuilder only
	# ever replaces its cached carve with a new array, never writes into it.
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	query._heights = heights.duplicate()
	query._top_offset = Meta.get_float(terrain, Meta.TOP_Y_OFFSET, 0.0)
	query._carved = carve.size() == query._heights.size() and not carve.is_empty()
	query._carve = carve if query._carved else PackedFloat32Array()
	var active: PackedByteArray = terrain.get_meta(Meta.CELL_ACTIVE, PackedByteArray())
	query._active = active.duplicate()
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	query._styles = styles.duplicate()
	var palette: Array = terrain.get_meta(Meta.STYLE_PALETTE, [])
	for style: Variant in palette:
		var name := ""
		if style is Dictionary:
			var entry: Dictionary = style
			name = str(entry.get("biome_style", ""))
		query._style_names.append(StringName(name))
	var rivers: Array = terrain.get_meta(Meta.RIVERS, [])
	query._rivers = rivers.duplicate(true)
	query._feature_offset = Meta.get_float(terrain, Meta.FEATURE_Y_OFFSET, 0.0)
	query.set_transform(terrain.global_transform if terrain.is_inside_tree() else terrain.transform)
	return query

## The terrain's global transform (it moved): no data copied again.
func set_transform(global_transform: Transform3D) -> void:
	_transform = global_transform
	_inverse = global_transform.affine_inverse()
	_normal_basis = global_transform.basis.inverse().transposed()

func get_transform() -> Transform3D:
	return _transform

## Global Y of the ground under `global_position` (its X / Z), NAN outside
## the map or over an empty cell.
func get_height(global_position: Vector3) -> float:
	var local := _inverse * global_position
	var h := _local_height(local.x, local.z)
	if is_nan(h):
		return NAN
	return (_transform * Vector3(local.x, h, local.z)).y

## True when there is ground under `global_position`.
func is_on_terrain(global_position: Vector3) -> bool:
	var local := _inverse * global_position
	return _cell(local.x, local.z) >= 0

## Normal (global, pointing up) of the ground facet under `global_position`,
## Vector3(NAN, NAN, NAN) where there is no ground.
func get_normal(global_position: Vector3) -> Vector3:
	var local := _inverse * global_position
	var cell := _cell(local.x, local.z)
	if cell < 0:
		return Vector3(NAN, NAN, NAN)
	var x0 := cell % (_resolution - 1)
	var z0 := cell / (_resolution - 1)
	var gx := (local.x + _half) / _spacing - float(x0)
	var gz := (local.z + _half) / _spacing - float(z0)
	var a := _vertex(x0, z0)
	var b := _vertex(x0 + 1, z0 + 1)
	var c := _vertex(x0 + 1, z0) if gx >= gz else _vertex(x0, z0 + 1)
	var normal := (b - a).cross(c - a)
	if normal.y < 0.0:
		normal = -normal
	normal = (_normal_basis * normal).normalized()
	return normal if normal.y >= 0.0 else -normal

## Palette style id of the ground under `global_position` (painted style,
## see the Inspector's Ground Styles), -1 where there is no ground.
func get_ground_style(global_position: Vector3) -> int:
	var local := _inverse * global_position
	var cell := _cell(local.x, local.z)
	if cell < 0 or cell >= _styles.size():
		return -1
	return _styles[cell]

## Name of the biome ground style under `global_position` (e.g. &"Grass"),
## &"" where there is no ground or for a custom style.
func get_ground_style_name(global_position: Vector3) -> StringName:
	var style := get_ground_style(global_position)
	if style < 0 or style >= _style_names.size():
		return &""
	return _style_names[style]

## Lowest and highest global Y of the ground grid (x, y).
func get_height_range() -> Vector2:
	if not _range_ready:
		_find_range()
	if is_nan(_local_range.x):
		return _local_range
	var low := (_transform * Vector3(0.0, _local_range.x, 0.0)).y
	var high := (_transform * Vector3(0.0, _local_range.y, 0.0)).y
	return Vector2(minf(low, high), maxf(low, high))

func _find_range() -> void:
	_range_ready = true
	if _heights.is_empty():
		_local_range = Vector2(NAN, NAN)
		return
	var low := INF
	var high := -INF
	for i in _heights.size():
		var h := _heights[i] - (_carve[i] if _carved else 0.0)
		low = minf(low, h)
		high = maxf(high, h)
	_local_range = Vector2(low + _top_offset, high + _top_offset)

## Global Y of the river water surface over `global_position` (its X / Z),
## NAN where there is no river water. The same surface as the drawn water
## (same cells, levels and triangles), so `global_position.y <
## get_water_level(global_position)` means under water, and the water depth
## there is get_water_level() - get_height(). The first call indexes the
## rivers (about 7 ms on a 256 map); then each call takes about 25 µs.
func get_water_level(global_position: Vector3) -> float:
	if not _water_ready:
		_build_water()
	if _water_lines.is_empty():
		return NAN
	var local := _inverse * global_position
	var cell := _cell(local.x, local.z)
	if cell < 0:
		return NAN
	var x0 := cell % (_resolution - 1)
	var z0 := cell / (_resolution - 1)
	var centre := Vector2((float(x0) + 0.5) * _spacing - _half, (float(z0) + 0.5) * _spacing - _half)
	if not _is_water_cell(centre):
		return NAN
	var tx := clampf((local.x + _half) / _spacing - float(x0), 0.0, 1.0)
	var tz := clampf((local.z + _half) / _spacing - float(z0), 0.0, 1.0)
	var h00 := _water_corner(x0, z0)
	var h11 := _water_corner(x0 + 1, z0 + 1)
	var h := 0.0
	if tx >= tz:
		var h10 := _water_corner(x0 + 1, z0)
		h = h00 + tx * (h10 - h00) + tz * (h11 - h10)
	else:
		var h01 := _water_corner(x0, z0 + 1)
		h = h00 + tz * (h01 - h00) + tx * (h11 - h01)
	return (_transform * Vector3(local.x, h, local.z)).y

## Takes `other`'s river index for get_water_level() when it has one and
## covers the same grid and rivers: for a newer query of the same terrain
## after edits that touched no river (LowpolyTerrainRuntime), so the index is
## not made again. The water levels follow the ground along the rivers only.
func share_water(other: LowpolyTerrainQuery) -> void:
	if other == null or not other._water_ready or _water_ready:
		return
	if other._resolution != _resolution or other._world_size != _world_size or other._feature_offset != _feature_offset or other._rivers != _rivers:
		return
	_water_ready = true
	_water_lines = other._water_lines
	_water_drop = other._water_drop
	_cell_buckets = other._cell_buckets
	_level_buckets = other._level_buckets

## Indexes the rivers for get_water_level(), as RiverMesher.water_begin()
## sees them: water cells within width / 2 + 0.7 cell of the drawn line,
## levels from RiverMesher.water_levels() (the line resampled every cell).
func _build_water() -> void:
	_water_ready = true
	if _resolution < 2 or _heights.size() != _resolution * _resolution:
		return
	var first := true
	for river_variant: Variant in _rivers:
		var river: Dictionary = FeatureStyle.migrate(river_variant, FeatureStyle.RIVER)
		var raw_points: Array = river.get("points", [])
		if raw_points.size() < 2:
			continue
		if first:
			# The water surface of a river group is styled after its first
			# river (RiverMesher.water_begin).
			_water_drop = river.get("surface_drop", Meta.DEFAULT_RIVER_SURFACE_DROP)
			first = false
		var raw_width: float = river.get("width", Meta.DEFAULT_RIVER_WIDTH)
		var width := maxf(raw_width, 0.01)
		var line := RiverMesher.water_levels(_heights, _resolution, _world_size, raw_points)
		var inclusion := width * 0.5 + _spacing * 0.70
		var reach := width * 0.5 + _spacing * 1.5
		var entry := {"raw": GridMath.dedupe_points(raw_points), "inclusion": inclusion,
			"points": line["points"], "levels": line["levels"], "reach": reach}
		var index := _water_lines.size()
		_water_lines.append(entry)
		var raw: Array[Vector2] = entry["raw"]
		for s in range(raw.size() - 1):
			_add_to_blocks(_cell_buckets, raw[s], raw[s + 1], inclusion, index, s)
		var points: Array[Vector2] = entry["points"]
		for s in range(points.size() - 1):
			_add_to_blocks(_level_buckets, points[s], points[s + 1], reach, index, s)

func _add_to_blocks(buckets: Dictionary, a: Vector2, b: Vector2, margin: float, river: int, segment: int) -> void:
	var block := _spacing * float(WATER_BLOCK)
	var x0 := floori((minf(a.x, b.x) - margin - _spacing + _half) / block)
	var x1 := floori((maxf(a.x, b.x) + margin + _spacing + _half) / block)
	var z0 := floori((minf(a.y, b.y) - margin - _spacing + _half) / block)
	var z1 := floori((maxf(a.y, b.y) + margin + _spacing + _half) / block)
	for bz in range(z0, z1 + 1):
		for bx in range(x0, x1 + 1):
			var key := Vector2i(bx, bz)
			var list: PackedInt32Array = buckets.get(key, PackedInt32Array())
			list.append(river)
			list.append(segment)
			buckets[key] = list

func _block_of(p: Vector2) -> Vector2i:
	var block := _spacing * float(WATER_BLOCK)
	return Vector2i(floori((p.x + _half) / block), floori((p.y + _half) / block))

## A water cell: its centre within a river's inclusion radius of its line.
func _is_water_cell(centre: Vector2) -> bool:
	var list: PackedInt32Array = _cell_buckets.get(_block_of(centre), PackedInt32Array())
	for k in range(0, list.size(), 2):
		var entry := _water_lines[list[k]]
		var raw: Array[Vector2] = entry["raw"]
		var s := list[k + 1]
		var inclusion: float = entry["inclusion"]
		if GridMath.distance_to_segment(centre, raw[s], raw[s + 1]) <= inclusion:
			return true
	return false

## Water surface (terrain-local Y) at grid corner (x, z): the ground, never
## above the level of the nearest river centre (RiverMesher._corner_levels:
## a segment counts for the corners of its box grown by its reach), minus
## the surface drop, plus the feature offset.
func _water_corner(x: int, z: int) -> float:
	var point := Vector2(float(x) * _spacing - _half, float(z) * _spacing - _half)
	var level := TerrainSampler.uncarved_height_in(_heights, _resolution, _world_size, point)
	var best := INF
	var best_level := 0.0
	var list: PackedInt32Array = _level_buckets.get(_block_of(point), PackedInt32Array())
	for k in range(0, list.size(), 2):
		var entry := _water_lines[list[k]]
		var points: Array[Vector2] = entry["points"]
		var levels: PackedFloat32Array = entry["levels"]
		var reach: float = entry["reach"]
		var s := list[k + 1]
		var a := points[s]
		var ab := points[s + 1] - a
		var min_x := clampi(int(floorf((minf(a.x, a.x + ab.x) - reach + _half) / _spacing)), 0, _resolution - 1)
		var max_x := clampi(int(ceilf((maxf(a.x, a.x + ab.x) + reach + _half) / _spacing)), 0, _resolution - 1)
		var min_z := clampi(int(floorf((minf(a.y, a.y + ab.y) - reach + _half) / _spacing)), 0, _resolution - 1)
		var max_z := clampi(int(ceilf((maxf(a.y, a.y + ab.y) + reach + _half) / _spacing)), 0, _resolution - 1)
		if x < min_x or x > max_x or z < min_z or z > max_z:
			continue
		var length_squared := ab.length_squared()
		var inverse_length := 1.0 / length_squared if length_squared > 0.000001 else 0.0
		var t := clampf((point - a).dot(ab) * inverse_length, 0.0, 1.0)
		var distance := point.distance_to(a + ab * t)
		if distance < best:
			best = distance
			best_level = lerpf(levels[s], levels[s + 1], t)
	if best < INF:
		level = minf(level, best_level)
	return level - _water_drop + _feature_offset

## First point where the ray from `from` along `direction` goes down through
## the ground, within `max_distance` m; Vector3(NAN, NAN, NAN) when it does
## not. Marches in half cells, then refines (cm).
func get_intersection(from: Vector3, direction: Vector3, max_distance: float = 1000.0) -> Vector3:
	var none := Vector3(NAN, NAN, NAN)
	if direction.length_squared() == 0.0:
		return none
	var dir := direction.normalized()
	var scale := _transform.basis.get_scale()
	var step := maxf(_spacing * minf(absf(scale.x), absf(scale.z)) * 0.5, 0.05)
	var previous_t := 0.0
	var previous_gap := NAN
	var t := 0.0
	while t <= max_distance:
		var p := from + dir * t
		var h := get_height(p)
		var gap := p.y - h if not is_nan(h) else NAN
		if not is_nan(gap) and gap <= 0.0:
			if t == 0.0:
				return Vector3(p.x, h, p.z)
			if not is_nan(previous_gap):
				return _refine(from, dir, previous_t, t)
			# Came over the edge of the map / a hole below the ground: the
			# side of the terrain, not its top.
		previous_t = t
		previous_gap = gap
		t += step
	return none

## Bisection between a point above the ground (t0) and one below (t1).
func _refine(from: Vector3, dir: Vector3, t0: float, t1: float) -> Vector3:
	for i in 20:
		var mid := (t0 + t1) * 0.5
		var p := from + dir * mid
		var h := get_height(p)
		if is_nan(h) or p.y - h > 0.0:
			t0 = mid
		else:
			t1 = mid
	var hit := from + dir * t1
	var ground := get_height(hit)
	return Vector3(hit.x, ground if not is_nan(ground) else hit.y, hit.z)

## Cell index under terrain-local (x, z), -1 outside or empty.
func _cell(x: float, z: float) -> int:
	if _resolution < 2:
		return -1
	var gx := (x + _half) / _spacing
	var gz := (z + _half) / _spacing
	var last := float(_resolution - 1)
	if gx < 0.0 or gz < 0.0 or gx > last or gz > last:
		return -1
	var cx := mini(int(gx), _resolution - 2)
	var cz := mini(int(gz), _resolution - 2)
	var index := cz * (_resolution - 1) + cx
	if not _active.is_empty() and (index >= _active.size() or _active[index] == 0):
		return -1
	return index

## Drawn height at terrain-local (x, z), NAN without ground.
func _local_height(x: float, z: float) -> float:
	var cell := _cell(x, z)
	if cell < 0:
		return NAN
	var x0 := cell % (_resolution - 1)
	var z0 := cell / (_resolution - 1)
	var tx := clampf((x + _half) / _spacing - float(x0), 0.0, 1.0)
	var tz := clampf((z + _half) / _spacing - float(z0), 0.0, 1.0)
	var row := z0 * _resolution + x0
	var i11 := row + _resolution + 1
	var i_mid := row + 1 if tx >= tz else row + _resolution
	var h00 := _heights[row]
	var h11 := _heights[i11]
	var h_mid := _heights[i_mid]
	if _carved:
		h00 -= _carve[row]
		h11 -= _carve[i11]
		h_mid -= _carve[i_mid]
	if tx >= tz:
		return h00 + tx * (h_mid - h00) + tz * (h11 - h_mid) + _top_offset
	return h00 + tz * (h_mid - h00) + tx * (h11 - h_mid) + _top_offset

func _vertex(x: int, z: int) -> Vector3:
	var i := z * _resolution + x
	var h := _heights[i] - (_carve[i] if _carved else 0.0) + _top_offset
	return Vector3(float(x) * _spacing - _half, h, float(z) * _spacing - _half)
