# Frame-time bench: the same scripted fight every run, so two commits can be compared.
#
#   python tools/frame_bench.py --godot <godot_console.exe> --out <data dir> [--project <other checkout>]
#
# Headless (the default) it times everything that is not drawing: scripts, physics,
# particles bookkeeping. With --window it also reports draw calls, primitives and the
# renderer's own CPU/GPU time. The numbers belong to the machine that ran it: use them
# to compare commits, never as Quest frame times.
extends Node3D

const CASES := [
	["tank", "outdoor"], ["tank", "city"], ["jeep", "beach"], ["heli", "debug"], ["plane", "town"],
]
const WARMUP := 216        # frames before timing starts (3 s at 72 Hz)
const FRAMES := 1440       # 20 s of simulated fight
const HEAD := Vector3(0, 1.3, 0)

var main: Node3D
var _hands := {}
var _head: XRPositionalTracker
var _report := []


func _ready() -> void:
	for side in ["left_hand", "right_hand"]:
		var t := XRControllerTracker.new()
		t.name = side
		t.profile = "/interaction_profiles/oculus/touch_controller"
		XRServer.add_tracker(t)
		_hands[side] = t
	_head = XRPositionalTracker.new()
	_head.type = XRServer.TRACKER_HEAD
	_head.name = "head"
	XRServer.add_tracker(_head)
	_feed()
	_run.call_deferred()


func _physics_process(_delta: float) -> void:
	_feed()


func _feed() -> void:
	_head.set_pose("default", Transform3D(Basis(), HEAD), Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	for side in _hands:
		var at := Vector3(-0.23 if side == "left_hand" else 0.27, 1.0, -0.3)
		for pose in ["grip", "aim"]:
			_hands[side].set_pose(pose, Transform3D(Basis(), at), Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)


func _run() -> void:
	main = load("res://scenes/main.tscn").instantiate()
	add_child(main)
	while main.menu == null:
		await get_tree().process_frame
	var old: Node3D = main.rig
	var rig := XRRig.new()
	rig.process_mode = Node.PROCESS_MODE_ALWAYS
	main.add_child(rig)
	main.rig = rig
	old.queue_free()
	rig.to_menu_anchor(main.hangar)
	if DisplayServer.get_name() != "headless":
		RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	# voice lines stream in over the first seconds; do not time that
	for i in 300:
		await get_tree().process_frame
	for case in CASES:
		await _case(case[0], case[1])
	var f := FileAccess.open("user://frame_bench.json", FileAccess.WRITE)
	f.store_string(JSON.stringify(_report, "  "))
	f.close()
	print("[bench] done")
	get_tree().quit(0)


func _case(vehicle: String, level: String) -> void:
	if main.menu == null:
		main.to_menu()
		await get_tree().process_frame
	Game.rng.seed = 4242
	seed(4242)
	Game.vehicle = vehicle
	Game.time_of_day = 0
	main.menu.start_requested.emit(Game.Mode.SOLO, level, 1, "")
	var v: Node3D = main.current_vehicle
	var em: EnemyManager = null
	for c in main.world.get_children():
		if c is EnemyManager:
			em = c
	if v.has_method("quick_start"):
		v.quick_start()
	em.wave = 4            # a full mixed wave: tanks, jeeps, squads, planes, mortars
	em._spawn_wave()
	var windowed := DisplayServer.get_name() != "headless"
	var rid := get_viewport().get_viewport_rid()
	var times := PackedFloat64Array()
	var sums := {"draws": 0.0, "prims": 0.0, "render_cpu": 0.0, "gpu": 0.0}
	var last := Time.get_ticks_usec()
	for i in WARMUP + FRAMES:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		if i >= WARMUP:
			times.append((now - last) / 1000.0)
			if windowed:
				sums.draws += Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
				sums.prims += Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
				sums.render_cpu += RenderingServer.viewport_get_measured_render_time_cpu(rid)
				sums.gpu += RenderingServer.viewport_get_measured_render_time_gpu(rid)
		# keep the fight going, whatever hits us
		Game.hp = 100.0
		_drive(v, i)
		if i % 36 == 0:
			_blast(v, i)
		last = Time.get_ticks_usec()
	times.sort()
	var total := 0.0
	for t in times:
		total += t
	var row := {"vehicle": vehicle, "level": level, "frames": times.size(), "avg_ms": total / times.size(),
		"p95_ms": times[int(times.size() * 0.95)], "p99_ms": times[int(times.size() * 0.99)],
		"max_ms": times[times.size() - 1]}
	if windowed:
		for k in sums:
			row[k] = sums[k] / times.size()
	_report.append(row)
	print("[bench] ", JSON.stringify(row))
	main.to_menu()
	for i in 30:
		await get_tree().process_frame


func _drive(v: Node3D, i: int) -> void:
	if not is_instance_valid(v):
		return
	v.set_stick_drive(Vector2(0.3 * sin(i * 0.004), 0.7))
	v.set_stick_turret(Vector2(0.5 * sin(i * 0.02), 0.0))
	v.set_mg(i % 144 < 72)
	if i % 200 == 0:
		v.stick_fire()


# A steady supply of explosions near the player, as in a busy fight.
func _blast(v: Node3D, i: int) -> void:
	if not is_instance_valid(v):
		return
	var a := i * 0.7
	var at := v.global_position + Vector3(cos(a) * 25.0, 0.0, sin(a) * 25.0)
	at.y = main.terrain.height(at.x, at.z) + 0.5
	main.fx.explosion(at, i % 72 == 0, v.global_position)
