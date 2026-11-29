extends SceneTree
## A wide river ("fleuve") made only with the plugin's map generator (no
## plugin code changed): the Senegal savanna preset, one wide winding main
## river (river_width 16 cells = 24 m, 3.5 m deep) and two tributaries,
## built with TerrainBuilder.rebuild_all, then filmed from four viewpoints
## (high along the river, from the bank, the confluence, overview).
## Real window, kept off screen:
##   godot --path . --rendering-method forward_plus --position -3000,-3000 --resolution 1600x900 --script res://tools/render_fleuve.gd -- [--seed=7] [--width=16] [--depth=3.5] [--network=1] [--opacity=0.9] [--mobile=1]
## Images in results/fleuve/.

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const WaterholeMesher = preload(ADDON + "mesh/waterhole_mesher.gd")
const RECIPE := ADDON + "generation/presets/senegal_savanna_map.tres"
const OUT := "res://results/fleuve"

var _terrain: Node3D
var _builder: TerrainBuilder
var _heights: PackedFloat32Array
var _resolution := 0
var _world_size := 0.0
var _suffix := ""

func _initialize() -> void:
	var args := {"seed": "7", "width": "16", "depth": "3.5", "network": "0", "opacity": "", "mobile": "0"}
	for arg in OS.get_cmdline_user_args():
		var parts := arg.trim_prefix("--").split("=", true, 1)
		if parts.size() == 2:
			args[parts[0]] = parts[1]
	get_root().msaa_3d = Viewport.MSAA_4X
	RenderingServer.directional_shadow_atlas_set_size(8192, true)
	RenderingServer.directional_soft_shadow_filter_set_quality(RenderingServer.SHADOW_QUALITY_SOFT_HIGH)

	var root := Node3D.new()
	root.name = "Fleuve"
	get_root().add_child(root)
	_add_lighting(root)
	_terrain = Node3D.new()
	_terrain.name = "LowpolyTerrain"
	root.add_child(_terrain)
	TerrainData.initialize(_terrain)
	var recipe: MapRecipe = (load(RECIPE) as MapRecipe).duplicate()
	recipe.size = 256
	recipe.cell_size = 1.5
	recipe.river_count = 3
	recipe.river_width = float(args["width"])
	recipe.river_depth = float(args["depth"])
	recipe.river_meander = 0.75
	recipe.track_count = 2
	recipe.track_network = args["network"] == "1"
	var t0 := Time.get_ticks_msec()
	var stats: Dictionary = MapGenerator.generate(_terrain, recipe, int(args["seed"]))
	# --opacity=0.9: another water colour (a copy of the biome, the preset
	# is not touched); by default the biome's own water.
	if args["opacity"] != "":
		var biome: Resource = (_terrain.get_meta(Meta.BIOME) as Resource).duplicate()
		biome.set("water_color", Color(0.22, 0.36, 0.34, float(args["opacity"])))
		_terrain.set_meta(Meta.BIOME, biome)
	# --mobile=1: the phone water (no screen copy, depth from the mesh).
	_terrain.set_meta(Meta.RIVER_MOBILE_WATER, args["mobile"] == "1")
	_suffix = "_mobile" if args["mobile"] == "1" else ""
	_builder = TerrainBuilder.new()
	_builder.owner_provider = func() -> Node: return root
	_builder.rebuild_all(_terrain)
	print("map %s, built in %d ms" % [str(stats), Time.get_ticks_msec() - t0])
	var horizon: Node3D = (load("res://world/map_horizon.gd") as GDScript).new()
	horizon.name = "MapHorizon"
	horizon.set("boundary_walls", false)
	_terrain.add_child(horizon)
	horizon.call("rebuild")
	_heights = _terrain.get_meta(Meta.HEIGHTS)
	_resolution = _terrain.get_meta(Meta.RESOLUTION)
	_world_size = _terrain.get_meta(Meta.WORLD_SIZE)

	var rivers: Array = _terrain.get_meta(Meta.RIVERS, [])
	print("rivers %d, width %.1f m, depth %.1f m" % [rivers.size(), float(_terrain.get_meta(Meta.RIVER_WIDTH, 0.0)), float(_terrain.get_meta(Meta.RIVER_DEPTH, 0.0))])
	if rivers.is_empty():
		push_error("no river generated")
		quit(1)
		return
	var camera := Camera3D.new()
	camera.name = "Camera"
	camera.far = 1500.0
	root.add_child(camera)
	camera.current = true
	var out_dir := ProjectSettings.globalize_path(OUT)
	DirAccess.make_dir_recursive_absolute(out_dir)
	for shot in _shots(rivers):
		await _capture(camera, shot, out_dir)
	quit(0)

func _shots(rivers: Array) -> Array[Dictionary]:
	var main: Array = (rivers[0] as Dictionary)["points"]
	var width: float = _terrain.get_meta(Meta.RIVER_WIDTH, 20.0)
	var shots: Array[Dictionary] = []
	# High over the river, looking along it.
	var m := main.size() / 2
	var mid: Vector2 = main[m]
	var dir := _direction(main, m)
	shots.append({"name": "fleuve_haut", "from": _at(mid - dir * 70.0 + dir.orthogonal() * 25.0, 32.0), "to": _at(mid + dir * 60.0, 0.0)})
	# From the bank, at eye height, looking up the river.
	var k := main.size() * 2 / 5
	var p: Vector2 = main[k]
	var d := _direction(main, k)
	var bank := p + d.orthogonal() * (width * 0.5 + 7.0) - d * 10.0
	shots.append({"name": "fleuve_berge", "from": _at(bank, 1.8), "to": _at(p + d * 40.0, 0.0), "fov": 60.0})
	# Where the first tributary meets the main river.
	if rivers.size() > 1:
		var tributary: Array = (rivers[1] as Dictionary)["points"]
		var join: Vector2 = tributary[tributary.size() - 1]
		var back := _direction(tributary, tributary.size() - 2)
		shots.append({"name": "fleuve_confluence", "from": _at(join - back * 45.0 + back.orthogonal() * 15.0, 18.0), "to": _at(join, 0.0)})
	# Overview from high up.
	shots.append({"name": "fleuve_ensemble", "from": Vector3(-_world_size * 0.55, 150.0, _world_size * 0.55), "to": Vector3(0.0, 0.0, 0.0), "fov": 50.0})
	return shots

func _direction(points: Array, i: int) -> Vector2:
	var a: Vector2 = points[maxi(i - 2, 0)]
	var b: Vector2 = points[mini(i + 2, points.size() - 1)]
	return (b - a).normalized()

func _capture(camera: Camera3D, shot: Dictionary, out_dir: String) -> void:
	camera.fov = shot.get("fov", 55.0)
	camera.look_at_from_position(shot["from"], shot["to"])
	for f in range(30):
		await RenderingServer.frame_post_draw
	var image := get_root().get_texture().get_image()
	image.convert(Image.FORMAT_RGB8)
	image.save_jpg("%s/%s%s.jpg" % [out_dir, shot["name"], _suffix], 0.9)
	print("wrote ", shot["name"])

func _ground(p: Vector2) -> float:
	var carve := _builder.get_river_carve(_terrain)
	return WaterholeMesher.surface_height(_heights, carve, _resolution, _world_size, p)

func _at(p: Vector2, lift: float) -> Vector3:
	var half := _world_size * 0.5 - 2.0
	var c := Vector2(clampf(p.x, -half, half), clampf(p.y, -half, half))
	return Vector3(c.x, _ground(c) + lift, c.y)

func _add_lighting(root: Node3D) -> void:
	var environment := (load("res://world/savanna_environment.tres") as Environment).duplicate(true)
	environment.ssao_enabled = true
	environment.fog_depth_begin = 140.0
	environment.fog_depth_end = 700.0
	var world_environment := WorldEnvironment.new()
	world_environment.name = "WorldEnvironment"
	world_environment.environment = environment
	root.add_child(world_environment)
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.rotation_degrees = Vector3(-30.0, -40.0, 0.0)
	sun.light_energy = 1.5
	sun.light_color = Color(1.0, 0.88, 0.72)
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 220.0
	root.add_child(sun)
