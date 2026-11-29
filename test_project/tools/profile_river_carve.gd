extends SceneTree
## Where the river carve time goes on the open world (1 024 cells, seed 7):
## compute_carve (whole, then per river), the waterhole carve, and the
## changed-chunk diff of TerrainBuilder.rebuild_river_carve.
##   godot --headless --path . --script res://tools/profile_river_carve.gd

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const RiverMesher = preload(ADDON + "mesh/river_mesher.gd")
const WaterholeMesher = preload(ADDON + "mesh/waterhole_mesher.gd")
const OPEN_WORLD := ADDON + "generation/presets/senegal_savanna_open_world_map.tres"

func _initialize() -> void:
	var t := Node3D.new()
	t.name = "LowpolyTerrain"
	root.add_child(t)
	TerrainData.initialize(t)
	var recipe: MapRecipe = (load(OPEN_WORLD) as MapRecipe).duplicate()
	MapGenerator.generate(t, recipe, 7)
	var resolution: int = t.get_meta(Meta.RESOLUTION)
	var rivers: Array = t.get_meta(Meta.RIVERS, [])
	var points := 0
	for r: Dictionary in rivers:
		points += (r.get("points", []) as Array).size()
	print("resolution %d, rivers %d, points %d, waterholes %d" % [resolution, rivers.size(), points, (t.get_meta(Meta.WATERHOLES, []) as Array).size()])
	for pass_index in 3:
		var t0 := Time.get_ticks_usec()
		var carve := RiverMesher.compute_carve(t)
		var t1 := Time.get_ticks_usec()
		WaterholeMesher.add_carve(t, carve)
		var t2 := Time.get_ticks_usec()
		var previous := carve.duplicate()
		previous[12345] += 1.0
		var t3 := Time.get_ticks_usec()
		var same := previous == carve
		var t4 := Time.get_ticks_usec()
		var count := 0
		for index in carve.size():
			if carve[index] != previous[index]:
				count += 1
		var t5 := Time.get_ticks_usec()
		print("pass %d: compute_carve %.1f | waterholes %.1f | compare %.2f | diff loop %.1f (%d) ms" % [pass_index, (t1 - t0) / 1000.0, (t2 - t1) / 1000.0, (t4 - t3) / 1000.0, (t5 - t4) / 1000.0, count])
	var builder := TerrainBuilder.new()
	builder.get_river_carve(t)
	var river: Dictionary = rivers[0]
	var target: Vector2 = (river["points"] as Array)[(river["points"] as Array).size() / 2]
	var spacing: float = float(t.get_meta(Meta.WORLD_SIZE)) / float(resolution - 1)
	var half: float = float(t.get_meta(Meta.WORLD_SIZE)) * 0.5
	var vx := int((target.x + half) / spacing)
	var vz := int((target.y + half) / spacing)
	for pass_index in 4:
		var heights: PackedFloat32Array = t.get_meta(Meta.HEIGHTS)
		heights = heights.duplicate()
		heights[vz * resolution + vx] += 0.5 if pass_index % 2 == 0 else -0.5
		t.set_meta(Meta.HEIGHTS, heights)
		var rect := Rect2(target - Vector2(2, 2), Vector2(4, 4))
		var t0 := Time.get_ticks_usec()
		var lines := RiverMesher.river_lines(t)
		var t1 := Time.get_ticks_usec()
		var window: Variant = RiverMesher.changed_windows(t, builder._river_lines_cache[t.get_instance_id()], lines)
		var t2 := Time.get_ticks_usec()
		var t3 := Time.get_ticks_usec()
		var changed := builder.rebuild_river_carve_near(t, rect)
		var t4 := Time.get_ticks_usec()
		print("near: river_lines %.1f | changed_windows %.1f (%s) | whole near %.1f ms (+%d chunks)" % [(t1 - t0) / 1000.0, (t2 - t1) / 1000.0, str(window), (t4 - t3) / 1000.0, changed.size()])
	quit()
