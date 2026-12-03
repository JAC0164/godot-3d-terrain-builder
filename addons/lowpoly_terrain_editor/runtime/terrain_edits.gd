@tool
extends RefCounted
## Ground edits made by a game (LowpolyTerrainRuntime.set_height /
## raise_area / flatten_area / paint_style), and their save format
## (export_edits / import_edits). Pure data in terrain-local space, like the
## editor's Brush: the runtime rebuilds the meshes (commit_edits).
## Heights are ground levels before the river carve (the drawn height under a
## river bed is lower), kept within the terrain's height range.

const Meta = preload("../core/terrain_meta.gd")
const GridMath = preload("../core/grid_math.gd")
const TerrainData = preload("../core/terrain_data.gd")
const TerrainSnapshot = preload("../core/terrain_snapshot.gd")

enum Op { RAISE, FLATTEN }

## Most bytes import() unpacks (a 4097 x 4097 map edited everywhere is less).
const MAX_UNPACKED := 256 * 1024 * 1024
## First 4 bytes of export_edits() data, then the unpacked size. "LTE2"
## (written): the blocks of BLOCK x BLOCK values that changed. "LTE1" (still
## read): one rectangle around every change.
const FORMAT := 0x3245544C
const FORMAT_RECT := 0x3145544C
const BLOCK := 32
const MASK_BYTES := BLOCK * BLOCK / 8

## Vertex heights inside the circle: RAISE adds `value` (m) times the brush
## falloff (whole at the centre, none at the edge), FLATTEN blends towards the
## level `value` by it. Returns the terrain-local X / Z rectangle of the
## vertices that changed, empty when none did. `base` (base_of): keeps what
## the edit may change first (keep_heights).
static func shape(terrain: Node3D, op: Op, center: Vector2, radius: float, value: float, base: Dictionary = {}) -> Rect2:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size := Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	if resolution < 2 or heights.size() != resolution * resolution or radius <= 0.0:
		return Rect2()
	var low := TerrainData.height_min(terrain)
	var high := TerrainData.height_max(terrain)
	var top_offset := Meta.get_float(terrain, Meta.TOP_Y_OFFSET, 0.0)
	var target := value - top_offset
	var spacing := world_size / float(resolution - 1)
	var grid := GridMath.local_to_grid(center, resolution, world_size)
	var reach := radius / spacing
	var changed := Rect2i()
	var x_from := maxi(int(floorf(grid.x - reach)), 0)
	var x_to := mini(int(ceilf(grid.x + reach)), resolution - 1)
	var z_from := maxi(int(floorf(grid.y - reach)), 0)
	var z_to := mini(int(ceilf(grid.y + reach)), resolution - 1)
	keep_heights(terrain, base, Rect2i(x_from, z_from, x_to - x_from + 1, z_to - z_from + 1))
	for z in range(z_from, z_to + 1):
		for x in range(x_from, x_to + 1):
			var point := GridMath.grid_to_local(x, z, resolution, world_size)
			var distance := Vector2(point.x, point.z).distance_to(center)
			if distance > radius:
				continue
			var falloff := GridMath.brush_falloff(distance, radius)
			var index := z * resolution + x
			var before := heights[index]
			var after := before + value * falloff if op == Op.RAISE else lerpf(before, target, falloff)
			after = clampf(after, low, high)
			if after != before:
				heights[index] = after
				changed = _grow(changed, Vector2i(x, z))
	if not changed.has_area():
		return Rect2()
	terrain.set_meta(Meta.HEIGHTS, heights)
	return vertex_rect_to_local(changed, resolution, world_size)

## The ground level of the vertex nearest `point` set to `level`.
static func set_level(terrain: Node3D, point: Vector2, level: float, base: Dictionary = {}) -> Rect2:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size := Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	if resolution < 2 or heights.size() != resolution * resolution:
		return Rect2()
	var grid := GridMath.local_to_grid(point, resolution, world_size)
	var x := clampi(roundi(grid.x), 0, resolution - 1)
	var z := clampi(roundi(grid.y), 0, resolution - 1)
	var index := z * resolution + x
	var after := clampf(level - Meta.get_float(terrain, Meta.TOP_Y_OFFSET, 0.0), TerrainData.height_min(terrain), TerrainData.height_max(terrain))
	if heights[index] == after:
		return Rect2()
	keep_heights(terrain, base, Rect2i(x, z, 1, 1))
	heights[index] = after
	terrain.set_meta(Meta.HEIGHTS, heights)
	return vertex_rect_to_local(Rect2i(x, z, 1, 1), resolution, world_size)

## Palette style `style` on the cells whose centre is inside the circle (at
## least the cell under `center`). Returns the changed cells' rectangle.
static func paint(terrain: Node3D, center: Vector2, radius: float, style: int, base: Dictionary = {}) -> Rect2:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size := Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	var palette: Array = terrain.get_meta(Meta.STYLE_PALETTE, [])
	var cells := resolution - 1
	if cells < 1 or styles.size() != cells * cells or style < 0 or style >= palette.size():
		return Rect2()
	var spacing := world_size / float(cells)
	var half := world_size * 0.5
	var reach := radius / spacing + 1.0
	var cx := (center.x + half) / spacing - 0.5
	var cz := (center.y + half) / spacing - 0.5
	var under := Vector2i(clampi(int(floorf(cx + 0.5)), 0, cells - 1), clampi(int(floorf(cz + 0.5)), 0, cells - 1))
	var changed := Rect2i()
	var x_from := maxi(int(floorf(cx - reach)), 0)
	var x_to := mini(int(ceilf(cx + reach)), cells - 1)
	var z_from := maxi(int(floorf(cz - reach)), 0)
	var z_to := mini(int(ceilf(cz + reach)), cells - 1)
	keep_styles(terrain, base, Rect2i(x_from, z_from, x_to - x_from + 1, z_to - z_from + 1).merge(Rect2i(under, Vector2i.ONE)))
	for z in range(z_from, z_to + 1):
		for x in range(x_from, x_to + 1):
			var cell_centre := Vector2((float(x) + 0.5) * spacing - half, (float(z) + 0.5) * spacing - half)
			if cell_centre.distance_to(center) > radius and Vector2i(x, z) != under:
				continue
			var index := z * cells + x
			if styles[index] != style:
				styles[index] = style
				changed = _grow(changed, Vector2i(x, z))
	if not changed.has_area():
		return Rect2()
	terrain.set_meta(Meta.CELL_STYLES, styles)
	# A cell's corners are its vertices: one more row / column of them.
	return vertex_rect_to_local(Rect2i(changed.position, changed.size + Vector2i.ONE), resolution, world_size)

## The data the edits change, as it was before them (what export_edits()
## compares with). It starts empty: the edits (shape, set_level, paint,
## import_edits, given it) keep each BLOCK x BLOCK block of heights / cell
## styles the first time they reach it (keep_heights / keep_styles), instead
## of a copy of the whole map (~8 MB on a 1024 map, kept for the game).
## Changes made to the data by other means are not in it.
static func base_of(terrain: Node3D) -> Dictionary:
	return {"resolution": Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION), "heights": {}, "cell_styles": {}}

## Keeps in `base` (base_of; nothing when empty) the heights of the blocks
## that the vertex rectangle `vertices` reaches, unless kept already.
static func keep_heights(terrain: Node3D, base: Dictionary, vertices: Rect2i) -> void:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	if base.is_empty() or base.get("resolution") != resolution:
		return
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	if heights.size() != resolution * resolution:
		return
	var kept: Dictionary = base["heights"]
	for key: Vector2i in _blocks_of(vertices, resolution):
		if not kept.has(key):
			var rect := _block_rect(key.x, key.y, resolution)
			var bytes := PackedByteArray()
			for z in range(rect.position.y, rect.end.y):
				var start := z * resolution + rect.position.x
				bytes.append_array(heights.slice(start, start + rect.size.x).to_byte_array())
			kept[key] = bytes

## Keeps in `base` the cell styles of the blocks the cell rectangle `cells_rect` reaches.
static func keep_styles(terrain: Node3D, base: Dictionary, cells_rect: Rect2i) -> void:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var cells := resolution - 1
	if base.is_empty() or base.get("resolution") != resolution:
		return
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	if cells < 1 or styles.size() != cells * cells:
		return
	var kept: Dictionary = base["cell_styles"]
	for key: Vector2i in _blocks_of(cells_rect, cells):
		if not kept.has(key):
			var rect := _block_rect(key.x, key.y, cells)
			var bytes := PackedByteArray()
			for z in range(rect.position.y, rect.end.y):
				var start := z * cells + rect.position.x
				bytes.append_array(styles.slice(start, start + rect.size.x).to_byte_array())
			kept[key] = bytes

## The blocks of a width x width grid that `rect` reaches (clipped).
static func _blocks_of(rect: Rect2i, width: int) -> Array[Vector2i]:
	var result: Array[Vector2i] = []
	var clipped := rect.intersection(Rect2i(0, 0, width, width))
	if not clipped.has_area():
		return result
	for bz in range(clipped.position.y / BLOCK, (clipped.end.y - 1) / BLOCK + 1):
		for bx in range(clipped.position.x / BLOCK, (clipped.end.x - 1) / BLOCK + 1):
			result.append(Vector2i(bx, bz))
	return result

## The whole heights and cell styles as they were before the edits: the
## current ones with `base`'s blocks put back ({"heights", "cell_styles"}).
static func base_arrays(terrain: Node3D, base: Dictionary) -> Dictionary:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	var height_bytes := heights.to_byte_array()
	var style_bytes := styles.to_byte_array()
	if not base.is_empty() and base.get("resolution") == resolution:
		var kept_heights: Dictionary = base["heights"]
		var kept_styles: Dictionary = base["cell_styles"]
		_restore_blocks(height_bytes, resolution, kept_heights)
		_restore_blocks(style_bytes, resolution - 1, kept_styles)
	return {"heights": height_bytes.to_float32_array(), "cell_styles": style_bytes.to_int32_array()}

static func _restore_blocks(grid: PackedByteArray, width: int, kept: Dictionary) -> void:
	if grid.size() != width * width * 4:
		return
	for key: Vector2i in kept:
		var rect := _block_rect(key.x, key.y, width)
		var bytes: PackedByteArray = kept[key]
		var row := rect.size.x * 4
		for z in range(rect.position.y, rect.end.y):
			var from := (z - rect.position.y) * row
			var to := (z * width + rect.position.x) * 4
			for i in row:
				grid[to + i] = bytes[from + i]

## What changed since `base` (base_of), small: the heights and cell styles
## that differ (their current values, with a bit mask per BLOCK x BLOCK
## block that holds some), zstd-packed.
## Its size follows the area really edited, not how far apart the edits are.
## Empty when nothing changed or the grid size changed.
static func export_edits(terrain: Node3D, base: Dictionary) -> PackedByteArray:
	if base.is_empty():
		return PackedByteArray()
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	var cells := resolution - 1
	if heights.size() != resolution * resolution or base.get("resolution") != resolution:
		return PackedByteArray()
	var kept_heights: Dictionary = base["heights"]
	var kept_styles: Dictionary = base["cell_styles"]
	var height_changes := _pack_kept(heights.to_byte_array(), kept_heights, resolution)
	var style_changes := {"blocks": PackedInt32Array(), "masks": PackedByteArray(), "values": PackedByteArray()}
	if styles.size() == cells * cells:
		style_changes = _pack_kept(styles.to_byte_array(), kept_styles, cells)
	var height_blocks: PackedInt32Array = height_changes["blocks"]
	var style_blocks: PackedInt32Array = style_changes["blocks"]
	if height_blocks.is_empty() and style_blocks.is_empty():
		return PackedByteArray()
	var delta := {
		"resolution": resolution,
		"world_size": Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE),
		"block": BLOCK,
		"heights": height_changes,
		"cell_styles": style_changes,
	}
	var bytes := var_to_bytes(delta)
	# The unpacked size first: zstd data needs it to be unpacked.
	var header := PackedByteArray()
	header.resize(8)
	header.encode_u32(0, FORMAT)
	header.encode_u32(4, bytes.size())
	return header + bytes.compress(FileAccess.COMPRESSION_ZSTD)

## Puts export_edits() data back on the terrain (same map, same grid size).
## Returns the terrain-local rectangle it changed, or null when `data` is not
## edits of this terrain. `base` (base_of): keeps what it changes first.
static func import_edits(terrain: Node3D, data: PackedByteArray, base: Dictionary = {}) -> Variant:
	if data.size() <= 8 or not data.decode_u32(0) in [FORMAT, FORMAT_RECT]:
		return null
	var size := data.decode_u32(4)
	if size == 0 or size > MAX_UNPACKED:
		return null
	var unpacked := data.slice(8).decompress(size, FileAccess.COMPRESSION_ZSTD)
	# No objects decoded: only plain data comes out of a save file.
	var value: Variant = bytes_to_var(unpacked) if not unpacked.is_empty() else null
	if not (value is Dictionary):
		return null
	var delta: Dictionary = value
	if data.decode_u32(0) == FORMAT:
		return _import_blocks(terrain, delta, base)
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size := Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var saved_resolution: Variant = delta.get("resolution")
	var saved_world_size: Variant = delta.get("world_size")
	if not delta.get("delta", false) or not (saved_resolution is int) or saved_resolution != resolution or not (saved_world_size is float):
		return null
	var saved_size: float = saved_world_size
	if not is_equal_approx(saved_size, world_size):
		return null
	var area := Rect2()
	for key: String in ["vertex_rect", "cell_rect"]:
		var rect_value: Variant = delta.get(key)
		if rect_value == null:
			continue
		if not (rect_value is Rect2i):
			return null
		var rect: Rect2i = rect_value
		var width := resolution if key == "vertex_rect" else resolution - 1
		var grid_key := "heights" if key == "vertex_rect" else "cell_styles"
		var block_value: Variant = delta.get(grid_key)
		if rect.position.x < 0 or rect.position.y < 0 or rect.end.x > width or rect.end.y > width or not (block_value is PackedByteArray):
			return null
		var block: PackedByteArray = block_value
		if block.size() != rect.size.x * rect.size.y * 4:
			return null
		if key == "vertex_rect":
			keep_heights(terrain, base, rect)
		else:
			keep_styles(terrain, base, rect)
		var vertices := rect if key == "vertex_rect" else Rect2i(rect.position, rect.size + Vector2i.ONE)
		var local := vertex_rect_to_local(vertices, resolution, world_size)
		area = local if not area.has_area() else area.merge(local)
	# Only what this format holds (heights, cell styles) is written.
	for key: String in delta.keys():
		if not key in ["delta", "resolution", "world_size", "vertex_rect", "cell_rect", "heights", "cell_styles"]:
			delta.erase(key)
	TerrainSnapshot.apply(terrain, delta)
	return area

## Puts an "LTE2" save (export_edits) back: checks every block first, then
## writes them. Returns the terrain-local rectangle around them, or null.
static func _import_blocks(terrain: Node3D, delta: Dictionary, base: Dictionary = {}) -> Variant:
	var resolution := Meta.get_int(terrain, Meta.RESOLUTION, Meta.DEFAULT_RESOLUTION)
	var world_size := Meta.get_float(terrain, Meta.WORLD_SIZE, Meta.DEFAULT_WORLD_SIZE)
	var saved_resolution: Variant = delta.get("resolution")
	var saved_world_size: Variant = delta.get("world_size")
	if not (saved_resolution is int) or saved_resolution != resolution or not (saved_world_size is float) or delta.get("block") != BLOCK:
		return null
	var saved_size: float = saved_world_size
	if not is_equal_approx(saved_size, world_size):
		return null
	var height_value: Variant = delta.get("heights")
	var style_value: Variant = delta.get("cell_styles")
	var cells := resolution - 1
	if not _valid_changes(height_value, resolution) or not _valid_changes(style_value, cells):
		return null
	var height_changes: Dictionary = height_value
	var style_changes: Dictionary = style_value
	var heights: PackedFloat32Array = terrain.get_meta(Meta.HEIGHTS, PackedFloat32Array())
	var styles: PackedInt32Array = terrain.get_meta(Meta.CELL_STYLES, PackedInt32Array())
	var height_blocks: PackedInt32Array = height_changes["blocks"]
	var style_blocks: PackedInt32Array = style_changes["blocks"]
	if heights.size() != resolution * resolution or (not style_blocks.is_empty() and styles.size() != cells * cells):
		return null
	for i in range(0, height_blocks.size(), 2):
		keep_heights(terrain, base, _block_rect(height_blocks[i], height_blocks[i + 1], resolution))
	for i in range(0, style_blocks.size(), 2):
		keep_styles(terrain, base, _block_rect(style_blocks[i], style_blocks[i + 1], cells))
	var area := Rect2()
	if not height_blocks.is_empty():
		var grid := heights.to_byte_array()
		_unpack_changes(grid, resolution, height_changes)
		terrain.set_meta(Meta.HEIGHTS, grid.to_float32_array())
		for i in range(0, height_blocks.size(), 2):
			var local := vertex_rect_to_local(_block_rect(height_blocks[i], height_blocks[i + 1], resolution), resolution, world_size)
			area = local if not area.has_area() else area.merge(local)
	if not style_blocks.is_empty():
		var grid := styles.to_byte_array()
		_unpack_changes(grid, cells, style_changes)
		terrain.set_meta(Meta.CELL_STYLES, grid.to_int32_array())
		for i in range(0, style_blocks.size(), 2):
			var rect := _block_rect(style_blocks[i], style_blocks[i + 1], cells)
			var local := vertex_rect_to_local(Rect2i(rect.position, rect.size + Vector2i.ONE), resolution, world_size)
			area = local if not area.has_area() else area.merge(local)
	return area

## Changed values of a width x width grid (4 bytes each) in the blocks
## `base` kept (keep_heights / keep_styles): {blocks: bx, bz pairs (ordered
## by the first row that differs, then by bx), masks: MASK_BYTES per block
## (bit z * BLOCK + x set where the value changed, block-local), values:
## those values in that order, raw bytes}.
static func _pack_kept(current: PackedByteArray, kept: Dictionary, width: int) -> Dictionary:
	var found: Array[Vector3i] = []
	for key: Vector2i in kept:
		var rect := _block_rect(key.x, key.y, width)
		var bytes: PackedByteArray = kept[key]
		var row := rect.size.x * 4
		for z in range(rect.position.y, rect.end.y):
			var start := (z * width + rect.position.x) * 4
			var from := (z - rect.position.y) * row
			if current.slice(start, start + row) != bytes.slice(from, from + row):
				found.append(Vector3i(z, key.x, key.y))
				break
	found.sort()
	var blocks := PackedInt32Array()
	var masks := PackedByteArray()
	masks.resize(found.size() * MASK_BYTES)
	masks.fill(0)
	var values := PackedByteArray()
	values.resize(found.size() * BLOCK * BLOCK * 4)
	var count := 0
	for i in found.size():
		var key := Vector2i(found[i].y, found[i].z)
		blocks.append(key.x)
		blocks.append(key.y)
		var rect := _block_rect(key.x, key.y, width)
		var bytes: PackedByteArray = kept[key]
		for z in range(rect.position.y, rect.end.y):
			for x in range(rect.position.x, rect.end.x):
				var value := current.decode_u32((z * width + x) * 4)
				if value == bytes.decode_u32(((z - rect.position.y) * rect.size.x + x - rect.position.x) * 4):
					continue
				var bit := (z - rect.position.y) * BLOCK + (x - rect.position.x)
				masks[i * MASK_BYTES + (bit >> 3)] |= 1 << (bit & 7)
				values.encode_u32(count * 4, value)
				count += 1
	values.resize(count * 4)
	return {"blocks": blocks, "masks": masks, "values": values}

## True if `changes` is a _pack_kept result that fits a width x width grid:
## blocks inside it, one mask per block, bits only inside the (clipped)
## block, one value per bit.
static func _valid_changes(changes: Variant, width: int) -> bool:
	if not (changes is Dictionary):
		return false
	var dictionary: Dictionary = changes
	var blocks_value: Variant = dictionary.get("blocks")
	var masks_value: Variant = dictionary.get("masks")
	var values_value: Variant = dictionary.get("values")
	if not (blocks_value is PackedInt32Array and masks_value is PackedByteArray and values_value is PackedByteArray):
		return false
	var blocks: PackedInt32Array = blocks_value
	var masks: PackedByteArray = masks_value
	var values: PackedByteArray = values_value
	if _blocks_size(blocks, width) < 0 or masks.size() != blocks.size() / 2 * MASK_BYTES:
		return false
	var bits := 0
	for i in range(0, blocks.size(), 2):
		var rect := _block_rect(blocks[i], blocks[i + 1], width)
		for bit in BLOCK * BLOCK:
			if masks[i / 2 * MASK_BYTES + (bit >> 3)] & (1 << (bit & 7)) == 0:
				continue
			if bit % BLOCK >= rect.size.x or bit / BLOCK >= rect.size.y:
				return false
			bits += 1
	return values.size() == bits * 4

## Writes the values of `changes` (_valid_changes) into `grid` (width x width
## values, 4 bytes each).
static func _unpack_changes(grid: PackedByteArray, width: int, changes: Dictionary) -> void:
	var blocks: PackedInt32Array = changes["blocks"]
	var masks: PackedByteArray = changes["masks"]
	var values: PackedByteArray = changes["values"]
	var count := 0
	for i in range(0, blocks.size(), 2):
		var rect := _block_rect(blocks[i], blocks[i + 1], width)
		for bit in BLOCK * BLOCK:
			if masks[i / 2 * MASK_BYTES + (bit >> 3)] & (1 << (bit & 7)) == 0:
				continue
			var x := rect.position.x + bit % BLOCK
			var z := rect.position.y + bit / BLOCK
			grid.encode_u32((z * width + x) * 4, values.decode_u32(count * 4))
			count += 1

## Grid rectangle of block (bx, bz) in a width x width grid, clipped.
static func _block_rect(bx: int, bz: int, width: int) -> Rect2i:
	var x0 := bx * BLOCK
	var z0 := bz * BLOCK
	return Rect2i(x0, z0, mini(x0 + BLOCK, width) - x0, mini(z0 + BLOCK, width) - z0)

## How many values the blocks hold, or -1 if one is out of the grid.
static func _blocks_size(blocks: PackedInt32Array, width: int) -> int:
	if blocks.size() % 2 != 0:
		return -1
	var total := 0
	for i in range(0, blocks.size(), 2):
		if blocks[i] < 0 or blocks[i + 1] < 0 or blocks[i] * BLOCK >= width or blocks[i + 1] * BLOCK >= width:
			return -1
		var rect := _block_rect(blocks[i], blocks[i + 1], width)
		total += rect.size.x * rect.size.y
	return total

## Terrain-local X / Z rectangle of the cells around a vertex rectangle (the
## faces those vertices belong to).
static func vertex_rect_to_local(rect: Rect2i, resolution: int, world_size: float) -> Rect2:
	var spacing := world_size / float(resolution - 1)
	var half := world_size * 0.5
	return Rect2(float(rect.position.x - 1) * spacing - half, float(rect.position.y - 1) * spacing - half,
		float(rect.size.x + 1) * spacing, float(rect.size.y + 1) * spacing)

static func _grow(rect: Rect2i, point: Vector2i) -> Rect2i:
	if not rect.has_area():
		return Rect2i(point, Vector2i.ONE)
	return rect.expand(point).expand(point + Vector2i.ONE)
