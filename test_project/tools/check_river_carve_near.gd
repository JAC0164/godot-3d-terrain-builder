extends SceneTree
## TerrainBuilder.rebuild_river_carve_near (carve redone only where a height
## edit can change it) gives exactly the carve of a whole-map pass, and its
## changed chunks hold every chunk whose carve really changed. Edits ON the
## rivers (raise, dig, a deep dip that lowers a long reach) and near
## waterholes, on the savanna (192) and the open world (1 024, seed 7, timed).
##   godot --headless --path . --script res://tools/check_river_carve_near.gd

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const RiverMesher = preload(ADDON + "mesh/river_mesher.gd")
const WaterholeMesher = preload(ADDON + "mesh/waterhole_mesher.gd")
const WaterholeStyle = preload(ADDON + "styles/waterhole_style.gd")
const SAVANNA := ADDON + "generation/presets/senegal_savanna_map.tres"
const OPEN_WORLD := ADDON + "generation/presets/senegal_savanna_open_world_map.tres"

var _failures := 0

func _initialize() -> void:
	_run("savanna 192", SAVANNA, 192, 40)
	_run("open world 1024", OPEN_WORLD, 0, 24)
	if _failures == 0:
		print("check_river_carve_near: OK")
	else:
		print("check_river_carve_near: %d FAILED" % _failures)
	quit(1 if _failures > 0 else 0)

func _fail(message: String) -> void:
	_failures += 1
	print("FAIL ", message)

func _run(label: String, recipe_path: String, cells: int, count: int) -> void:
	var t := Node3D.new()
	t.name = "LowpolyTerrain"
	root.add_child(t)
	TerrainData.initialize(t)
	var recipe: MapRecipe = (load(recipe_path) as MapRecipe).duplicate()
	if cells > 0:
		recipe.size = cells
		recipe.cell_size = 1.5
	MapGenerator.generate(t, recipe, 7)
	var resolution: int = t.get_meta(Meta.RESOLUTION)
	var world_size: float = t.get_meta(Meta.WORLD_SIZE)
	var spacing := world_size / float(resolution - 1)
	var half := world_size * 0.5
	var rivers: Array = t.get_meta(Meta.RIVERS, [])
	if rivers.is_empty():
		# This seed draws none here: one across the map, over its hills.
		var line: Array[Vector2] = []
		for i in 25:
			var f := float(i) / 24.0
			line.append(Vector2(lerpf(-0.45, 0.45, f) * world_size, sin(f * 7.0) * 0.2 * world_size))
		rivers = [{"points": line, "width": 4.0, "depth": 1.2}]
		t.set_meta(Meta.RIVERS, rivers)
	var targets: Array[Vector2] = []
	for river: Dictionary in rivers:
		for point: Vector2 in river.get("points", []):
			targets.append(point)
	for hole in WaterholeStyle.shapes(t):
		targets.append(hole.bounds.get_center())

	var builder := TerrainBuilder.new()
	builder.get_river_carve(t)
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	var near_ms := 0.0
	var full_ms := 0.0
	var worst_near := 0.0
	var changed_edits := 0
	var kind_ms := [0.0, 0.0, 0.0]
	var kind_worst := [0.0, 0.0, 0.0]
	for edit in count:
		var center := targets[rng.randi_range(0, targets.size() - 1)] + Vector2(rng.randf_range(-3.0, 3.0), rng.randf_range(-3.0, 3.0))
		var radius := rng.randf_range(1.5, 6.0)
		# Raise, dig, or a deep dip (lowers the water level downstream).
		var kind := edit % 3
		var amount := rng.randf_range(0.5, 2.0) if kind == 0 else (-rng.randf_range(0.5, 2.0) if kind == 1 else -8.0)
		var heights: PackedFloat32Array = t.get_meta(Meta.HEIGHTS)
		heights = heights.duplicate()
		var x0 := clampi(int(floorf((center.x - radius + half) / spacing)), 0, resolution - 1)
		var x1 := clampi(int(ceilf((center.x + radius + half) / spacing)), 0, resolution - 1)
		var z0 := clampi(int(floorf((center.y - radius + half) / spacing)), 0, resolution - 1)
		var z1 := clampi(int(ceilf((center.y + radius + half) / spacing)), 0, resolution - 1)
		for z in range(z0, z1 + 1):
			for x in range(x0, x1 + 1):
				var p := Vector2(float(x) * spacing - half, float(z) * spacing - half)
				var d := p.distance_to(center)
				if d < radius:
					heights[z * resolution + x] += amount * (1.0 - d / radius)
		t.set_meta(Meta.HEIGHTS, heights)
		var rect := Rect2(center - Vector2(radius, radius), Vector2(radius, radius) * 2.0)

		var before := builder.get_river_carve(t)
		var t0 := Time.get_ticks_usec()
		var chunks := builder.rebuild_river_carve_near(t, rect)
		var ms := (Time.get_ticks_usec() - t0) / 1000.0
		near_ms += ms
		worst_near = maxf(worst_near, ms)
		kind_ms[kind] += ms
		kind_worst[kind] = maxf(kind_worst[kind], ms)
		var got := builder.get_river_carve(t)

		t0 = Time.get_ticks_usec()
		var want := RiverMesher.compute_carve(t)
		WaterholeMesher.add_carve(t, want)
		full_ms += (Time.get_ticks_usec() - t0) / 1000.0
		if got != want:
			var diffs := 0
			for i in want.size():
				if got[i] != want[i]:
					diffs += 1
			_fail("%s edit %d (kind %d): carve differs at %d vertices" % [label, edit, kind, diffs])
			continue
		# Every chunk whose carve changed must be in the returned list.
		if before != want:
			changed_edits += 1
			var missing := 0
			for i in want.size():
				if want[i] != before[i]:
					var bounds := {"min_x": i % resolution, "max_x": i % resolution, "min_z": i / resolution, "max_z": i / resolution}
					for key in builder.chunks_for_vertex_bounds(t, bounds):
						if not chunks.has(key):
							missing += 1
			if missing > 0:
				_fail("%s edit %d: %d changed vertices in chunks not returned" % [label, edit, missing])
	print("%s: %d edits on rivers / waterholes (%d changed the carve), near %.1f ms avg (worst %.1f), whole pass %.1f ms avg" % [
		label, count, changed_edits, near_ms / count, worst_near, full_ms / count])
	var per_kind := float(count) / 3.0
	print("  raise %.1f (worst %.1f) | dig %.1f (worst %.1f) | deep dip %.1f (worst %.1f) ms avg" % [
		kind_ms[0] / per_kind, kind_worst[0], kind_ms[1] / per_kind, kind_worst[1], kind_ms[2] / per_kind, kind_worst[2]])
	if changed_edits == 0:
		_fail("%s: no edit changed the carve (test too weak)" % label)
	t.free()
