extends Node3D
## Many idle MeshInstance3D under a LightmapGI. Nothing in this scene ever moves.
## Keys: 1 2 3 mode, C count, S surfaces, Esc quit. Benchmark: -- --bench --out=/path/bench.json

enum Mode { DYNAMIC, DISABLED, DYNAMIC_NO_LIGHTMAP }

const MODE_NAMES: Array[String] = [
	"dynamic + lightmap",
	"disabled + lightmap",
	"dynamic, no lightmap",
]
const COUNTS: Array[int] = [100, 300, 1000]
const SURFACES: Array[int] = [1, 4]
const METRICS: Array[String] = ["render_cpu_ms", "setup_cpu_ms", "cpu_sum_ms", "wall_ms"]

# One benchmark round per possible order of the modes, so that slow drift (heat,
# clock speed) and "goes first after a rebuild" hit every mode equally often.
const ROUND_ORDERS: Array[Array] = [
	[0, 1, 2], [2, 1, 0], [1, 2, 0], [0, 2, 1], [2, 0, 1], [1, 0, 2],
]
const WARMUP_SEC := 0.4
const SAMPLE_SEC := 0.8
const MIN_FRAMES := 10

# The wall of things: all of it fits the fixed camera and window of this project.
const GRID_SIZE := Vector2(16.0, 9.0)
const GRID_Z := -4.0
const THING_SIZE := 0.25

var mode := Mode.DYNAMIC
var count := 0
var surfaces := 0
var probe_source := "baked"

var last_usec := 0
var undrawn_frames := 0
var samples: Dictionary = {}

@onready var viewport_rid := get_viewport().get_viewport_rid()
@onready var lightmap: LightmapGI = $LightmapGI
@onready var things: Node3D = $Things
@onready var label: Label = $CanvasLayer/Label


func _ready() -> void:
	RenderingServer.viewport_set_measure_render_time(viewport_rid, true)
	if DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED:
		push_warning("V-Sync could not be disabled, wall_ms is capped.")

	# If somebody baked the scene in the editor, the real bake is used.
	if lightmap.light_data == null:
		lightmap.light_data = _make_probe_data()
		probe_source = "synthetic"

	_clear_samples()
	_set_case(COUNTS[1], SURFACES[1], Mode.DYNAMIC)

	var bench := false
	var out_path := "user://bench.json"
	for arg in OS.get_cmdline_user_args():
		if arg == "--bench":
			bench = true
		elif arg.begins_with("--out="):
			out_path = arg.trim_prefix("--out=")
	if bench:
		set_process_unhandled_key_input(false)
		_run_benchmark(out_path)
	else:
		_run_label()


## The smallest valid probe data: 4 probes, 1 tetrahedron around the whole room and
## 1 BSP node with that tetrahedron on both sides. No lightmap texture is needed,
## because dynamic objects only read the probes. "probe_data" is the property in
## which a baked .lmbake file stores the same thing.
func _make_probe_data() -> LightmapGIData:
	var bounds := AABB(Vector3(-10, -6, -8), Vector3(20, 12, 16))
	var origin := bounds.position
	var points := PackedVector3Array([
		origin,
		origin + Vector3(bounds.size.x * 3.0, 0, 0),
		origin + Vector3(0, bounds.size.y * 3.0, 0),
		origin + Vector3(0, 0, bounds.size.z * 3.0),
	])

	# 9 SH coefficients per probe. Only the constant one is set, to orange, so that it
	# is easy to see whether the things are lit by the probes.
	var sh := PackedColorArray()
	sh.resize(points.size() * 9)
	sh.fill(Color(0, 0, 0))
	for i in points.size():
		sh[i * 9] = Color(0.6, 0.25, 0.05)

	# A BSP node is a plane (4 floats) and two children (2 ints) in 6 * 32 bits.
	# A negative child is a leaf: -(tetrahedron + 1).
	var bsp := PackedFloat32Array([0.0, 1.0, 0.0, 0.0]).to_byte_array()
	bsp.append_array(PackedInt32Array([-1, -1]).to_byte_array())

	var data := LightmapGIData.new()
	data.set("probe_data", {
		"bounds": bounds,
		"points": points,
		"sh": sh,
		"tetrahedra": PackedInt32Array([0, 1, 2, 3]),
		"bsp": bsp.to_int32_array(),
		"interior": false,
		"baked_exposure": 1.0,
	})
	var stored: Dictionary = data.get("probe_data")
	if stored["points"] != points or stored["bounds"] != bounds:
		push_error("The engine did not take the synthetic probe data.")
	return data


func _set_case(new_count: int, new_surfaces: int, new_mode: Mode) -> void:
	mode = new_mode
	if new_count != count or new_surfaces != surfaces:
		count = new_count
		surfaces = new_surfaces
		_rebuild()
	var gi := GeometryInstance3D.GI_MODE_DYNAMIC
	if mode == Mode.DISABLED:
		gi = GeometryInstance3D.GI_MODE_DISABLED
	for thing: MeshInstance3D in things.get_children():
		thing.gi_mode = gi
	lightmap.visible = mode != Mode.DYNAMIC_NO_LIGHTMAP


func _rebuild() -> void:
	for thing in things.get_children():
		thing.free()
	var mesh := _make_mesh()
	var columns := ceili(sqrt(count * GRID_SIZE.x / GRID_SIZE.y))
	var rows := ceili(float(count) / columns)
	var cell := GRID_SIZE / Vector2(columns, rows)
	for i in count:
		var thing := MeshInstance3D.new()
		thing.mesh = mesh
		@warning_ignore("integer_division")
		var row := i / columns
		thing.position = Vector3(
				(i % columns + 0.5) * cell.x - GRID_SIZE.x * 0.5,
				(row + 0.5) * cell.y - GRID_SIZE.y * 0.5,
				GRID_Z)
		things.add_child(thing)


## A cube cut into as many slabs as there are surfaces, each with its own material.
func _make_mesh() -> ArrayMesh:
	var box := BoxMesh.new()
	box.size = Vector3(THING_SIZE, THING_SIZE / surfaces, THING_SIZE)
	var mesh := ArrayMesh.new()
	for i in surfaces:
		var arrays := box.get_mesh_arrays()
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for v in vertices.size():
			vertices[v].y += (i + 0.5) * box.size.y - THING_SIZE * 0.5
		arrays[Mesh.ARRAY_VERTEX] = vertices
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		var material := StandardMaterial3D.new()
		material.albedo_color = Color.WHITE.darkened(0.15 * i)
		mesh.surface_set_material(i, material)
	return mesh


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	var render := RenderingServer.viewport_get_measured_render_time_cpu(viewport_rid)
	var setup := RenderingServer.get_frame_setup_time_cpu()
	samples["render_cpu_ms"].append(render)
	samples["setup_cpu_ms"].append(setup)
	samples["cpu_sum_ms"].append(render + setup)
	samples["wall_ms"].append((now - last_usec) / 1000.0)
	last_usec = now
	if not DisplayServer.window_can_draw():
		undrawn_frames += 1


func _clear_samples() -> void:
	for metric in METRICS:
		samples[metric] = []


func _render_info(info: RenderingServer.ViewportRenderInfo) -> int:
	return RenderingServer.viewport_get_render_info(
			viewport_rid, RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, info)


func _median(values: Array) -> float:
	if values.is_empty():
		return NAN
	var sorted := values.duplicate()
	sorted.sort()
	@warning_ignore("integer_division")
	var middle := sorted.size() / 2
	if sorted.size() % 2 == 1:
		return sorted[middle]
	return (sorted[middle - 1] + sorted[middle]) * 0.5


## Lets the engine draw by itself for a while.
func _wait(seconds: float) -> void:
	var end := Time.get_ticks_usec() + int(seconds * 1_000_000.0)
	var frames := 0
	while Time.get_ticks_usec() < end or frames < MIN_FRAMES:
		await get_tree().process_frame
		frames += 1


#region Interactive

func _unhandled_key_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key == null or not key.is_pressed() or key.is_echo():
		return
	match key.keycode:
		KEY_1:
			_set_case(count, surfaces, Mode.DYNAMIC)
		KEY_2:
			_set_case(count, surfaces, Mode.DISABLED)
		KEY_3:
			_set_case(count, surfaces, Mode.DYNAMIC_NO_LIGHTMAP)
		KEY_C:
			_set_case(COUNTS[(COUNTS.find(count) + 1) % COUNTS.size()], surfaces, mode)
		KEY_S:
			_set_case(count, SURFACES[(SURFACES.find(surfaces) + 1) % SURFACES.size()], mode)
		KEY_ESCAPE:
			get_tree().quit()
			return
		_:
			return
	_clear_samples()


func _run_label() -> void:
	while true:
		await _wait(0.5)
		label.text = "\n".join([
			"[1] [2] [3]  mode: %s" % MODE_NAMES[mode],
			"[C]  things: %d     [S]  surfaces each: %d     probes: %s" % [count, surfaces, probe_source],
			"",
			"viewport render CPU  %.3f ms" % _median(samples["render_cpu_ms"]),
			"frame setup CPU  %.3f ms" % _median(samples["setup_cpu_ms"]),
			"sum  %.3f ms" % _median(samples["cpu_sum_ms"]),
			"wall frame time  %.3f ms" % _median(samples["wall_ms"]),
			"objects %d, draw calls %d" % [
				_render_info(RenderingServer.VIEWPORT_RENDER_INFO_OBJECTS_IN_FRAME),
				_render_info(RenderingServer.VIEWPORT_RENDER_INFO_DRAW_CALLS_IN_FRAME),
			],
			"(medians of the last 0.5 s)",
		])
		_clear_samples()

#endregion
#region Benchmark

func _run_benchmark(out_path: String) -> void:
	# Opened first, so that a bad path fails now and not after the whole run.
	var file := FileAccess.open(out_path, FileAccess.WRITE)
	if file == null:
		printerr("Cannot write %s: %s" % [out_path, error_string(FileAccess.get_open_error())])
		get_tree().quit(1)
		return

	label.text = "Benchmark running, please keep this window visible."
	var started := Time.get_ticks_usec()
	var cases: Array[Dictionary] = []
	for case_count in COUNTS:
		for case_surfaces in SURFACES:
			for case_mode in Mode.size():
				var rounds := {}
				for metric in METRICS:
					rounds[metric] = []
				cases.append({
					"count": case_count,
					"surfaces": case_surfaces,
					"mode": MODE_NAMES[case_mode],
					"frames": 0,
					"rounds": rounds,
				})

	# Every case once without recording, so that pipelines are compiled.
	for case_index in cases.size():
		await _show_case(cases, case_index)

	undrawn_frames = 0
	for order in ROUND_ORDERS:
		for group in range(0, cases.size(), Mode.size()):
			for case_mode: int in order:
				var case := cases[group + case_mode]
				await _show_case(cases, group + case_mode)
				_clear_samples()
				await _wait(SAMPLE_SEC)
				case["frames"] += samples["wall_ms"].size()
				case["objects"] = _render_info(RenderingServer.VIEWPORT_RENDER_INFO_OBJECTS_IN_FRAME)
				case["draw_calls"] = _render_info(RenderingServer.VIEWPORT_RENDER_INFO_DRAW_CALLS_IN_FRAME)
				for metric in METRICS:
					case["rounds"][metric].append(_median(samples[metric]))

	var report := {
		"godot": Engine.get_version_info(),
		"debug_build": OS.is_debug_build(),
		"os": OS.get_name(),
		"cpu": OS.get_processor_name(),
		"gpu": RenderingServer.get_video_adapter_name(),
		"rendering_method": RenderingServer.get_current_rendering_method(),
		"rendering_driver": RenderingServer.get_current_rendering_driver_name(),
		"vsync_disabled": DisplayServer.window_get_vsync_mode() == DisplayServer.VSYNC_DISABLED,
		"probes": probe_source,
		"undrawn_frames": undrawn_frames,
		"duration_sec": (Time.get_ticks_usec() - started) / 1_000_000.0,
		"cases": cases,
		"differences": _differences(cases),
	}
	for case in cases:
		case["summary"] = {}
		for metric in METRICS:
			case["summary"][metric] = _summary(case["rounds"][metric])

	_print_report(report)
	file.store_string(JSON.stringify(report, "\t", false))
	file.close()
	print("JSON: ", ProjectSettings.globalize_path(out_path))
	get_tree().quit()


func _show_case(cases: Array[Dictionary], index: int) -> void:
	_set_case(cases[index]["count"], cases[index]["surfaces"], (index % Mode.size()) as Mode)
	await _wait(WARMUP_SEC)


func _summary(rounds: Array) -> Dictionary:
	return {"median": _median(rounds), "min": rounds.min(), "max": rounds.max()}


## "dynamic + lightmap" minus each control, taken within a round, where the modes ran
## right after each other.
func _differences(cases: Array[Dictionary]) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for group in range(0, cases.size(), Mode.size()):
		var lit: Array = cases[group + Mode.DYNAMIC]["rounds"]["cpu_sum_ms"]
		for control: int in [Mode.DISABLED, Mode.DYNAMIC_NO_LIGHTMAP]:
			var other: Array = cases[group + control]["rounds"]["cpu_sum_ms"]
			var rounds := []
			for i in lit.size():
				rounds.append(lit[i] - other[i])
			result.append({
				"count": cases[group]["count"],
				"surfaces": cases[group]["surfaces"],
				"minus": MODE_NAMES[control],
				"cpu_sum_ms": _summary(rounds),
			})
	return result


func _print_report(report: Dictionary) -> void:
	print("\nGodot %s, %s, %s, %s, %s probes" % [report["godot"]["string"], report["cpu"],
			report["gpu"], report["rendering_driver"], report["probes"]])
	print("Median of %d rounds [lowest .. highest round], milliseconds\n" % ROUND_ORDERS.size())
	print("%6s %5s  %-21s %-24s %-24s %-24s %-24s %7s %6s" % ["things", "surf.", "mode",
			"viewport render CPU", "frame setup CPU", "sum", "wall", "objects", "draws"])
	for case: Dictionary in report["cases"]:
		var cells: Array[String] = []
		for metric in METRICS:
			cells.append(_format_summary(case["summary"][metric]))
		print("%6d %5d  %-21s %-24s %-24s %-24s %-24s %7d %6d" % [case["count"], case["surfaces"],
				case["mode"], cells[0], cells[1], cells[2], cells[3], case["objects"], case["draw_calls"]])
	print("\nSum of \"%s\" minus the sum of a control, within each round" % MODE_NAMES[Mode.DYNAMIC])
	for difference: Dictionary in report["differences"]:
		print("%6d %5d  minus %-21s %s" % [difference["count"], difference["surfaces"],
				difference["minus"], _format_summary(difference["cpu_sum_ms"])])
	if report["undrawn_frames"] > 0:
		print("\nNOT VALID: the window could not be drawn in %d frames (covered or minimized)."
				% report["undrawn_frames"])
	print("")


func _format_summary(summary: Dictionary) -> String:
	return "%.3f [%.3f .. %.3f]" % [summary["median"], summary["min"], summary["max"]]

#endregion
