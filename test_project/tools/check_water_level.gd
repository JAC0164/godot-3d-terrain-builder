extends SceneTree
## LowpolyTerrainQuery.get_water_level() against the drawn river water
## (RiverMesher.build_water_union), on a savanna map with a wide river and two
## tributaries (256 cells, seed 7):
## - at the centre of every water top triangle, the level is that triangle's
##   height (same cells, levels and triangles as the mesh);
## - the cells with a level are exactly the cells that have water: NAN
##   everywhere else, and outside the map;
## - the terrain transform moves the level with it;
## - timing: first call (indexes the rivers), then µs per call.
## Exit code 1 if a check fails.
##   godot --headless --path . --script res://tools/check_water_level.gd

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const RiverMesher = preload(ADDON + "mesh/river_mesher.gd")
const RECIPE := ADDON + "generation/presets/senegal_savanna_map.tres"

var _failures := 0

func check(label: String, ok: bool) -> void:
	if not ok:
		_failures += 1
	print("%s  %s" % ["OK  " if ok else "FAIL", label])

func _initialize() -> void:
	var terrain := Node3D.new()
	terrain.name = "LowpolyTerrain"
	get_root().add_child(terrain)
	TerrainData.initialize(terrain)
	var recipe: MapRecipe = (load(RECIPE) as MapRecipe).duplicate()
	recipe.size = 256
	recipe.cell_size = 1.5
	recipe.river_count = 3
	recipe.river_width = 16
	recipe.river_depth = 3.5
	recipe.river_meander = 0.75
	MapGenerator.generate(terrain, recipe, 7)
	var rivers: Array = terrain.get_meta(Meta.RIVERS, [])
	check("map has 3 rivers (%d)" % rivers.size(), rivers.size() == 3)
	var carve := TerrainBuilder.new().get_river_carve(terrain)
	var water := RiverMesher.build_water_union(terrain, carve, rivers)
	var vertices: Array = water["vertices"]
	var normals: Array = water["normals"]
	var resolution: int = terrain.get_meta(Meta.RESOLUTION)
	var world_size: float = terrain.get_meta(Meta.WORLD_SIZE)
	var spacing := world_size / float(resolution - 1)
	var half := world_size * 0.5

	var query := LowpolyTerrainQuery.from_terrain(terrain, carve)
	var start := Time.get_ticks_usec()
	query.get_water_level(Vector3.ZERO)
	var build_ms := float(Time.get_ticks_usec() - start) / 1000.0

	# The level at each top triangle's centre is the triangle's height.
	var tops := 0
	var worst := 0.0
	var wet_cells := {}
	for i in range(0, vertices.size() - 2, 3):
		var n: Vector3 = normals[i]
		if n.y < 0.5:
			continue
		var centre: Vector3 = (vertices[i] + vertices[i + 1] + vertices[i + 2]) / 3.0
		tops += 1
		var level := query.get_water_level(centre)
		worst = maxf(worst, absf(level - centre.y) if not is_nan(level) else INF)
		wet_cells[Vector2i(floori((centre.x + half) / spacing), floori((centre.z + half) / spacing))] = true
	check("level = drawn water at %d triangle centres (worst %.6f m)" % [tops, worst], tops > 1000 and worst < 0.0001)

	# Cells with a level = cells with water.
	var wet := 0
	var wrong := 0
	start = Time.get_ticks_usec()
	for z in resolution - 1:
		for x in resolution - 1:
			var p := Vector3((float(x) + 0.5) * spacing - half, 0.0, (float(z) + 0.5) * spacing - half)
			var has_level := not is_nan(query.get_water_level(p))
			if has_level:
				wet += 1
			if has_level != wet_cells.has(Vector2i(x, z)):
				wrong += 1
	var calls := (resolution - 1) * (resolution - 1)
	var per_call := float(Time.get_ticks_usec() - start) / float(calls)
	check("level only where water is drawn (%d wet cells, %d of %d wrong)" % [wet, wrong, calls], wet > 500 and wrong == 0)
	check("NAN outside the map", is_nan(query.get_water_level(Vector3(half + 10.0, 0.0, 0.0))))

	# The terrain transform moves the level.
	var sample: Vector3 = (vertices[0] + vertices[1] + vertices[2]) / 3.0
	for i in range(0, vertices.size() - 2, 3):
		if (normals[i] as Vector3).y > 0.5:
			sample = (vertices[i] + vertices[i + 1] + vertices[i + 2]) / 3.0
			break
	var here := query.get_water_level(sample)
	var shift := Vector3(37.0, 5.0, -12.0)
	query.set_transform(Transform3D(Basis(), shift))
	var moved := query.get_water_level(sample + shift)
	check("transform moves the level (%.3f -> %.3f)" % [here, moved], absf(moved - (here + 5.0)) < 0.0001)
	query.set_transform(Transform3D.IDENTITY)

	print("first call %.1f ms (indexing), then %.2f µs per call" % [build_ms, per_call])
	print("CHECK %s: water level" % ("PASS" if _failures == 0 else "FAIL"))
	quit(1 if _failures > 0 else 0)
