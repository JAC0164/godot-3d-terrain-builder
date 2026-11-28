extends SceneTree
## Ground built whole: commit_edits() makes the edited chunks again on worker
## threads (_start_edit_chunks / _step_edit_chunks) instead of in the call.
## - commit_edits() itself is short (no chunk meshing in it);
## - once idle, every chunk mesh equals what the main-thread builder makes
##   from the same data (TerrainMesher.build_chunk_parts), surface by surface;
## - a second edit of the same chunks while their tasks run is not lost
##   (stale tasks are made again from the new data);
## - the ground collision agrees with the new ground;
## - ground_threads off: the old main-thread path, same meshes.
##   godot --headless --path . --script res://tools/check_edit_chunks_threaded.gd

const ADDON := "res://addons/lowpoly_terrain_editor/"
const Meta = preload(ADDON + "core/terrain_meta.gd")
const TerrainData = preload(ADDON + "core/terrain_data.gd")
const MapGenerator = preload(ADDON + "generation/map_generator.gd")
const MapRecipe = preload(ADDON + "generation/map_recipe.gd")
const TerrainBuilder = preload(ADDON + "mesh/terrain_builder.gd")
const TerrainMesher = preload(ADDON + "mesh/terrain_mesher.gd")
const RECIPE := ADDON + "generation/presets/senegal_savanna_map.tres"

var _failures := 0

func check(label: String, ok: bool) -> void:
	print("%s  %s" % ["OK  " if ok else "FAIL", label])
	if not ok:
		_failures += 1

func _initialize() -> void:
	_run.call_deferred()

func _world(world_name: String, threads: bool) -> LowpolyTerrainRuntime:
	var world := Node3D.new()
	world.name = world_name
	root.add_child(world)
	var t := Node3D.new()
	t.name = "LowpolyTerrain"
	world.add_child(t)
	TerrainData.initialize(t)
	var recipe: MapRecipe = (load(RECIPE) as MapRecipe).duplicate()
	recipe.size = 128
	recipe.cell_size = 1.5
	MapGenerator.generate(t, recipe, 7)
	t.set_meta(Meta.RUNTIME_BUILD, Meta.RUNTIME_BUILD_ALL)
	t.set_meta(Meta.COLLISION_ENABLED, true)
	var camera := Camera3D.new()
	camera.name = "Camera"
	world.add_child(camera)
	camera.current = true
	camera.global_position = Vector3(0, 30, 0)
	var runtime := LowpolyTerrainRuntime.new()
	runtime.name = "Runtime"
	runtime.build_on_ready = false
	runtime.ground_threads = threads
	t.add_child(runtime)
	runtime.build()
	await _idle(runtime)
	return runtime

func _idle(runtime: LowpolyTerrainRuntime) -> void:
	var guard := 0
	while (guard < 10 or not runtime.is_finished or not runtime.is_streaming_idle or runtime.has_pending_edits()) and guard < 20000:
		await process_frame
		guard += 1
	for i in 3:
		await physics_frame

## Chunks whose mesh differs from the main-thread builder's (vertices,
## normals, colours, per surface), out of all.
func _differing(t: Node3D) -> Vector2i:
	var builder := TerrainBuilder.new()
	var carve := builder.get_river_carve(t)
	var differing := 0
	var total := 0
	for node in t.get_node(Meta.GENERATED_CHUNKS_NAME).get_children():
		var chunk := node as MeshInstance3D
		if chunk == null or chunk.mesh == null:
			continue
		var parts := String(chunk.name).trim_prefix("Chunk_").split("_")
		if parts.size() != 2:
			continue
		total += 1
		var want: ArrayMesh = TerrainMesher.build_chunk_parts(t, carve, int(parts[0]), int(parts[1]))["mesh"]
		var got := chunk.mesh as ArrayMesh
		var same := got.get_surface_count() == want.get_surface_count()
		for s in got.get_surface_count() if same else 0:
			var a := got.surface_get_arrays(s)
			var b := want.surface_get_arrays(s)
			for k in [Mesh.ARRAY_VERTEX, Mesh.ARRAY_NORMAL, Mesh.ARRAY_COLOR]:
				if a[k] != b[k]:
					same = false
		if not same:
			differing += 1
	return Vector2i(differing, total)

func _ray(world: Node3D, x: float, z: float) -> float:
	var space := world.get_world_3d().direct_space_state
	var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(Vector3(x, 500.0, z), Vector3(x, -500.0, z)))
	return (hit["position"] as Vector3).y if not hit.is_empty() else NAN

func _run() -> void:
	var runtime: LowpolyTerrainRuntime = await _world("Threaded", true)
	var t := runtime.get_parent() as Node3D
	var center := Vector3(10.37, 0.0, -14.21)
	runtime.raise_area(center, 9.0, 3.0)
	var t0 := Time.get_ticks_usec()
	runtime.commit_edits()
	var commit_ms := (Time.get_ticks_usec() - t0) / 1000.0
	check("commit_edits %.1f ms, chunks still on the threads after it" % commit_ms, not runtime.is_streaming_idle)
	# Edited again at once: the tasks above are now stale.
	runtime.raise_area(center, 6.0, 2.0)
	runtime.commit_edits()
	await _idle(runtime)
	var diff := _differing(t)
	check("threaded: %d of %d chunk meshes differ from the main-thread builder" % [diff.x, diff.y], diff.x == 0 and diff.y > 0)
	var want := runtime.get_height(center)
	var got := _ray(t.get_parent() as Node3D, center.x, center.z)
	check("collision follows both edits (ray %.3f, ground %.3f)" % [got, want], absf(got - want) < 0.01)

	var plain: LowpolyTerrainRuntime = await _world("Plain", false)
	var plain_t := plain.get_parent() as Node3D
	plain.raise_area(center, 9.0, 3.0)
	plain.commit_edits()
	plain.raise_area(center, 6.0, 2.0)
	plain.commit_edits()
	await _idle(plain)
	var plain_diff := _differing(plain_t)
	var same_heights := (plain_t.get_meta(Meta.HEIGHTS) as PackedFloat32Array) == (t.get_meta(Meta.HEIGHTS) as PackedFloat32Array)
	check("ground_threads off: %d of %d chunk meshes differ, same heights as threaded" % [plain_diff.x, plain_diff.y], plain_diff.x == 0 and same_heights)
	print("RESULT: %s" % ("PASS" if _failures == 0 else "FAIL (%d)" % _failures))
	quit(1 if _failures > 0 else 0)
