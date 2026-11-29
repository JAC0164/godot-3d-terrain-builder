extends SceneTree
## The river current stored in the water mesh (RiverMesher flows -> CUSTOM0)
## for the water shader's flowing ripples, on a savanna map with a wide
## river and two tributaries (256 cells, seed 7):
## - one current per vertex, at most 1 long, on the water tops (skirts 0);
## - it points downstream: along the main and the tributaries, where the
##   water level drops, the current near the centre line goes the same way;
## - strongest mid-river, weaker at the banks;
## - it survives the chunk packing (pack_arrays / piece_arrays) and lands in
##   the mesh as CUSTOM0 (RG float), bit for bit.
## Exit code 1 if a check fails.
##   godot --headless --path . --script res://tools/check_river_flow.gd

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const RiverMesher = preload(ADDON + "mesh/river_mesher.gd")
const FeatureMesher = preload(ADDON + "mesh/feature_mesher.gd")
const MeshUtils = preload(ADDON + "mesh/mesh_utils.gd")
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
	var builder := TerrainBuilder.new()
	var carve := builder.get_river_carve(terrain)
	var water := RiverMesher.build_water_union(terrain, carve, rivers)
	var vertices: Array = water["vertices"]
	var uv2s: Array = water["uv2s"]
	var flows: Array = water["flows"]
	check("one current per vertex (%d / %d)" % [flows.size(), vertices.size()], flows.size() == vertices.size() and uv2s.size() == vertices.size())

	var longest := 0.0
	var moving := 0
	for flow: Vector2 in flows:
		longest = maxf(longest, flow.length())
		if flow.length() > 0.01:
			moving += 1
	check("currents at most 1 long (%.3f)" % longest, longest <= 1.0001)
	check("most vertices move (%d of %d)" % [moving, flows.size()], moving > flows.size() / 2)

	# Downstream, mid-river vs bank, near each river's centre line.
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS)
	var resolution: int = terrain.get_meta(Meta.RESOLUTION)
	var world_size: float = terrain.get_meta(Meta.WORLD_SIZE)
	var by_corner := {}
	for i in vertices.size():
		var v: Vector3 = vertices[i]
		var flow: Vector2 = flows[i]
		if flow.length() > 0.0:
			by_corner[Vector2i(roundi(v.x * 100.0), roundi(v.z * 100.0))] = flow
	var agree := 0
	var tested := 0
	var centre_sum := 0.0
	var bank_sum := 0.0
	var bank_count := 0
	for river: Dictionary in rivers:
		var line := RiverMesher.water_levels(heights, resolution, world_size, river["points"])
		var points: Array[Vector2] = line["points"]
		var levels: PackedFloat32Array = line["levels"]
		var width: float = river.get("width", 10.0)
		for i in range(4, points.size() - 4, 3):
			var drop := levels[i - 3] - levels[i + 3]
			if absf(drop) < 0.02:
				continue
			var downstream := (points[i + 3] - points[i - 3]).normalized() * signf(drop)
			var centre := _nearest(by_corner, points[i])
			if centre == Vector2.INF:
				continue
			tested += 1
			if centre.dot(downstream) > 0.0:
				agree += 1
			centre_sum += centre.length()
			var side := downstream.orthogonal() * (width * 0.5 - 1.0)
			var bank := _nearest(by_corner, points[i] + side)
			if bank != Vector2.INF:
				bank_sum += bank.length()
				bank_count += 1
	check("current goes downstream (%d of %d)" % [agree, tested], tested > 20 and agree >= int(tested * 0.95))
	var centre_mean := centre_sum / maxf(float(tested), 1.0)
	var bank_mean := bank_sum / maxf(float(bank_count), 1.0)
	check("stronger mid-river (%.2f) than at the banks (%.2f)" % [centre_mean, bank_mean], bank_count > 10 and centre_mean > bank_mean * 1.5)

	# Packing round trip and CUSTOM0 in the mesh.
	var packed_vertices := PackedVector3Array(vertices)
	var packed_flows := PackedVector2Array(flows)
	var packed := FeatureMesher.pack_arrays([packed_vertices, PackedVector3Array(water["normals"]), PackedVector2Array(water["uvs"]),
		PackedVector2Array(uv2s), packed_flows])
	var piece := FeatureMesher.piece_arrays([null, packed])
	var unpacked_flows: PackedVector2Array = piece[5]
	check("flows survive the chunk packing", unpacked_flows == packed_flows)
	var mesh := ArrayMesh.new()
	MeshUtils.add_packed_surface(mesh, piece[1], piece[2], null, piece[3], piece[4], unpacked_flows)
	var has_custom := (mesh.surface_get_format(0) & Mesh.ARRAY_FORMAT_CUSTOM0) != 0
	var stored: PackedFloat32Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_CUSTOM0] if has_custom else PackedFloat32Array()
	check("mesh has CUSTOM0 = the flows", has_custom and stored == packed_flows.to_byte_array().to_float32_array())
	var plain := ArrayMesh.new()
	MeshUtils.add_surface(plain, vertices, water["normals"], null, water["uvs"], [], uv2s, flows)
	var plain_stored: PackedFloat32Array = plain.surface_get_arrays(0)[Mesh.ARRAY_CUSTOM0]
	check("add_surface writes the same CUSTOM0", plain_stored == stored)

	print("CHECK %s: river flow" % ("PASS" if _failures == 0 else "FAIL"))
	quit(1 if _failures > 0 else 0)

## The current of the water vertex nearest `p` (within 2 m), or Vector2.INF.
func _nearest(by_corner: Dictionary, p: Vector2) -> Vector2:
	var best := Vector2.INF
	var best_distance := 4.0
	for key: Vector2i in by_corner:
		var d := Vector2(float(key.x) * 0.01, float(key.y) * 0.01).distance_squared_to(p)
		if d < best_distance:
			best_distance = d
			best = by_corner[key]
	return best
