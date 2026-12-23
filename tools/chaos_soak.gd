# Seeded monkey test for SOLO play. Drives the real scenes/main.tscn with a real
# XRRig whose controllers are fed through XRServer trackers, so sticks, buttons,
# hand poses, cockpit grabs, the pause board and on-foot movement all go through
# production code. Checks invariants after every step, and records every engine
# or script error (via OS.add_logger) with the step that produced it.
#
# Full run (all vehicles x all levels, ~10 min wall):
#   python tools/run_checks.py --godot <godot> --out <data dir> --only chaos
# Reproduce one case (same seed + same filters = same action sequence):
#   godot --headless --xr-mode off --fixed-fps 60 --path . tools/chaos_soak.tscn -- \
#       --seed=123 --vehicle=plane --level=volcano
# Other args: --episodes=N (first N combos), --skip-scripted, --only-scripted,
# --steps=N (random actions per episode), --verbose.
#
# Co-op and versus are deliberately not exercised here.
extends Node3D

const WALL_LIMIT_S := 1450.0
const STALL_LIMIT_S := 120.0
const HEAD := Vector3(0, 1.3, 0)

class Trap:
	extends Logger
	var mutex := Mutex.new()
	var entries: Array = []

	func _log_error(function: String, file: String, line: int, code: String, rationale: String,
			_editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
		if error_type == ERROR_TYPE_WARNING:
			return
		var msg := rationale if rationale != "" else code
		var where := "%s:%d %s" % [file, line, function]
		for bt in script_backtraces:
			if bt.get_frame_count() > 0:
				where = "%s:%d %s" % [bt.get_frame_file(0), bt.get_frame_line(0), bt.get_frame_function(0)]
				break
		mutex.lock()
		entries.append([msg, where])
		mutex.unlock()

	func drain() -> Array:
		mutex.lock()
		var out := entries
		entries = []
		mutex.unlock()
		return out

var main_inst: Node3D
var rig: XRRig
var trap := Trap.new()
var trackers := {}
var head_tracker: XRPositionalTracker
var _split_sweeps := 0   # consecutive sweeps with the walking body away from the head
var _head_basis := Basis()

# A headset re-reports its pose before every physics step; the rig resets the
# camera transform in places and relies on that.
class HeadFeed:
	extends Node
	var feed: Callable

	func _init() -> void:
		process_physics_priority = -1000
		process_mode = Node.PROCESS_MODE_ALWAYS

	func _physics_process(_delta: float) -> void:
		feed.call()
var rng := RandomNumberGenerator.new()

var seed_ := 0
var only_vehicle := ""
var only_level := ""
var max_episodes := -1
var steps_per_episode := 14
var skip_scripted := false
var only_scripted := false
var verbose := false

var _violations := {}          # key -> [count, first context]
var _ctx := "boot"
var _checks := 0
var _start_ms := 0
var _progress_ms := 0
var _baseline := {}
var _frames := 0

# ---------------------------------------------------------------- lifecycle
func _ready() -> void:
	seed_ = int(Time.get_unix_time_from_system()) % 1000000
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--seed="):
			seed_ = int(a.get_slice("=", 1))
		elif a.begins_with("--vehicle="):
			only_vehicle = a.get_slice("=", 1)
		elif a.begins_with("--level="):
			only_level = a.get_slice("=", 1)
		elif a.begins_with("--episodes="):
			max_episodes = int(a.get_slice("=", 1))
		elif a.begins_with("--steps="):
			steps_per_episode = int(a.get_slice("=", 1))
		elif a == "--skip-scripted":
			skip_scripted = true
		elif a == "--only-scripted":
			only_scripted = true
		elif a == "--verbose":
			verbose = true
	_start_ms = Time.get_ticks_msec()
	_progress_ms = _start_ms
	print("[chaos] seed=%d  (replay: -- --seed=%d --vehicle=<v> --level=<l>)" % [seed_, seed_])
	OS.add_logger(trap)
	_make_trackers()
	var head := HeadFeed.new()
	head.feed = _feed_head
	add_child(head)
	_run.call_deferred()

func _process(_delta: float) -> void:
	# A script error kills the coroutine that was driving the test; without this
	# the run would sit there until the outer timeout.
	var now := Time.get_ticks_msec()
	if (now - _start_ms) / 1000.0 > WALL_LIMIT_S:
		_violate("watchdog", "wall limit %ds reached" % int(WALL_LIMIT_S))
		_finish()
	elif (now - _progress_ms) / 1000.0 > STALL_LIMIT_S:
		_drain_errors()
		_violate("watchdog", "no progress for %ds (driver coroutine died?)" % int(STALL_LIMIT_S))
		_finish()

func _make_trackers() -> void:
	for side in ["left_hand", "right_hand"]:
		var t := XRControllerTracker.new()
		t.name = side
		t.profile = "/interaction_profiles/oculus/touch_controller"
		XRServer.add_tracker(t)
		trackers[side] = t
	# XRCamera3D follows the "head" tracker, as it does on a headset.
	head_tracker = XRPositionalTracker.new()
	head_tracker.type = XRServer.TRACKER_HEAD
	head_tracker.name = "head"
	XRServer.add_tracker(head_tracker)
	_look_from()
	_hand_rest()

func _look_from(basis_ := Basis()) -> void:
	_head_basis = basis_
	_feed_head()

func _feed_head() -> void:
	head_tracker.set_pose("default", Transform3D(_head_basis, HEAD), Vector3.ZERO, Vector3.ZERO,
		XRPose.XR_TRACKING_CONFIDENCE_HIGH)

# ---------------------------------------------------------------- run
func _run() -> void:
	main_inst = load("res://scenes/main.tscn").instantiate()
	add_child(main_inst)
	var deadline := Time.get_ticks_msec() + 60000
	while main_inst.menu == null and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	if main_inst.menu == null:
		_violate("boot", "menu never appeared")
		_finish()
		return
	_swap_in_xr_rig()
	await _frames_(30)
	# Sfx streams its VO in over the first seconds; take the baseline after it.
	await _to_menu()
	_baseline = _snapshot()
	print("[chaos] baseline ", _baseline)

	if not skip_scripted and only_vehicle == "" and only_level == "":
		await _scripted()
	if not only_scripted:
		await _episodes()
	_ctx = "final"
	await _to_menu()
	_check_menu_growth()
	_finish()

func _swap_in_xr_rig() -> void:
	# main._setup_rig() only builds an XRRig with a live OpenXR session. Build the
	# same node here and hand it to main; the trackers above feed it.
	var old: Node3D = main_inst.rig
	rig = XRRig.new()
	rig.process_mode = Node.PROCESS_MODE_ALWAYS
	main_inst.add_child(rig)
	main_inst.rig = rig
	old.queue_free()
	rig.to_menu_anchor(main_inst.hangar)
	_look_from()

func _finish() -> void:
	set_process(false)
	_drain_errors()
	var total := 0
	for k in _violations:
		total += int(_violations[k][0])
	print("\n===== CHAOS SOAK SUMMARY  seed=%d  %.0fs wall  %.0fs simulated  %d invariant sweeps =====" % [
		seed_, (Time.get_ticks_msec() - _start_ms) / 1000.0, _frames / 60.0, _checks])
	for k in _violations:
		print("[chaos] FAIL x%d  %s  | first: %s" % [_violations[k][0], k, _violations[k][1]])
	if _violations.is_empty():
		print("[chaos] CLEAN seed=%d" % seed_)
	else:
		print("[chaos] %d distinct violations (%d hits), seed=%d" % [_violations.size(), total, seed_])
	get_tree().quit(0 if _violations.is_empty() else 1)

func _violate(kind: String, detail: String) -> void:
	var key := "%s: %s" % [kind, detail]
	# Positions and counters vary hit to hit; group on the words.
	var re := RegEx.create_from_string("-?\\d+(\\.\\d+)?")
	var group := re.sub(key, "#", true)
	if _violations.has(group):
		_violations[group][0] += 1
		return
	_violations[group] = [1, "%s -> %s" % [_ctx, key]]
	print("[chaos] violation [%s] %s" % [_ctx, key])

func _drain_errors() -> void:
	for e in trap.drain():
		_violate("error", "%s @ %s" % [e[0], e[1]])

# ---------------------------------------------------------------- stepping
func _frames_(n: int, check_every := 6) -> void:
	for i in n:
		await get_tree().physics_frame
		_frames += 1
		_progress_ms = Time.get_ticks_msec()
		if i % check_every == check_every - 1 or i == n - 1:
			_check()

func _secs(s: float) -> void:
	# the project runs physics at 72 Hz, so never assume 60
	await _frames_(maxi(int(s * Engine.physics_ticks_per_second), 1))

# ---------------------------------------------------------------- controller input
func _set_input(side: String, name_: String, v: Variant) -> void:
	trackers[side].set_input(name_, v)

func _pose(side: String, local: Vector3, basis_ := Basis()) -> void:
	var t: XRControllerTracker = trackers[side]
	for p in ["grip", "aim"]:
		t.set_pose(p, Transform3D(basis_, local), Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)

func _hand_rest() -> void:
	# not mirrored: exact symmetry is a degenerate case no human produces
	_pose("left_hand", Vector3(-0.23, 1.02, -0.27))
	_pose("right_hand", Vector3(0.27, 0.99, -0.34))

func _release_all() -> void:
	for side in trackers:
		for b in ["grip_click", "ax_button", "by_button", "primary_click", "menu_button", "trigger_click"]:
			_set_input(side, b, false)
		_set_input(side, "grip", 0.0)
		_set_input(side, "trigger", 0.0)
		_set_input(side, "primary", Vector2.ZERO)

func _tap(side: String, button: String, hold := 0.1) -> void:
	_set_input(side, button, true)
	await _secs(hold)
	_set_input(side, button, false)
	await _secs(0.05)

func _trigger(side: String, hold := 0.15) -> void:
	_set_input(side, "trigger", 1.0)
	_set_input(side, "trigger_click", true)
	await _secs(hold)
	_set_input(side, "trigger", 0.0)
	_set_input(side, "trigger_click", false)
	await _secs(0.05)

func _move_hand_to(side: String, world_pos: Vector3, tip_offset := Vector3.ZERO) -> void:
	if not rig.is_inside_tree():
		return
	_pose(side, rig.global_transform.affine_inverse() * world_pos - tip_offset)

func _rand_stick() -> Vector2:
	var v := Vector2(rng.randf_range(-1, 1), rng.randf_range(-1, 1))
	return v.limit_length(1.0) if rng.randf() < 0.7 else Vector2(0, 1)

# ---------------------------------------------------------------- queries
func _playing() -> bool:
	return Game.state == Game.GState.PLAYING

func _on_foot() -> bool:
	return Game.player_mode == Game.PlayerMode.ON_FOOT

func _crew() -> Node3D:
	if not _playing():
		return null
	if _on_foot():
		return rig.on_foot_body
	var v: Variant = main_inst.current_vehicle
	return v if is_instance_valid(v) else null

func _enemy_manager() -> EnemyManager:
	if main_inst.world == null or not is_instance_valid(main_inst.world):
		return null
	for c in main_inst.world.get_children():
		if c is EnemyManager:
			return c
	return null

func _is_player_vehicle(n: Node) -> bool:
	return n is PlayerTank or n is PlayerPlane or n is PlayerAlt.Heli or n is PlayerJeep \
		or n is PlayerBoat or n is PlayerParachute

func _world_vehicles() -> Array:
	var out := []
	if main_inst.world and is_instance_valid(main_inst.world):
		for c in main_inst.world.get_children():
			if _is_player_vehicle(c) and not c.is_queued_for_deletion():
				out.append(c)
	return out

func _radius_limit(n: Node) -> float:
	var t: Terrain = main_inst.terrain
	var walled: bool = not t.cfg.get("rim", true)
	if n is PlayerPlane:
		return 380.0    # its own turn-back starts at 300
	if n is PlayerParachute:
		return 385.0
	if (n is PlayerAlt.Heli or n is PlayerBoat) and not walled:
		return maxf(t.arena_radius, Terrain.HALF - 20.0) + 3.0
	return t.arena_radius + 3.0

# ---------------------------------------------------------------- invariants
func _check() -> void:
	_checks += 1
	_drain_errors()
	var menus := get_tree().get_nodes_in_group("menu").filter(
		func(n: Node) -> bool: return not n.is_queued_for_deletion())
	if Game.hp < 0.0 or Game.hp > Game.MAX_HP or not is_finite(Game.hp):
		_violate("state", "hp out of range %f" % Game.hp)
	if not rig.is_inside_tree():
		_violate("state", "rig not in tree")
		return
	_check_finite(rig, "rig")
	_check_finite(rig.camera, "camera")
	if Game.paused != get_tree().paused:
		_violate("state", "Game.paused=%s but tree.paused=%s" % [Game.paused, get_tree().paused])
	if Game.state == Game.GState.MENU:
		if main_inst.world != null:
			_violate("state", "MENU with a live world")
		if Game.paused:
			_violate("state", "MENU while paused")
		if menus.size() != 1:
			_violate("state", "MENU has %d menu boards" % menus.size())
		if Game.player_mode != Game.PlayerMode.SEATED:
			_violate("state", "MENU while on foot")
		return
	if main_inst.world == null or not is_instance_valid(main_inst.world):
		_violate("state", "PLAYING without a world")
		return
	if menus.size() != (1 if Game.paused else 0):
		_violate("state", "PLAYING paused=%s has %d menu boards" % [Game.paused, menus.size()])
	if not main_inst.world.is_ancestor_of(rig):
		_violate("state", "rig is outside the level (parent %s)" % rig.get_parent().name)
	var crew := _crew()
	if _on_foot():
		if crew == null or not is_instance_valid(crew):
			_violate("state", "on foot without a body")
			return
		if not (crew as OnFootBody).enabled:
			_violate("state", "on foot with a disabled body")
		var apart := rig.camera.global_position - crew.global_position
		# XR Tools takes a few frames to re-centre after a knock or a wall;
		# only a split that lasts a second is a fault
		_split_sweeps = _split_sweeps + 1 if Vector2(apart.x, apart.z).length() > 2.0 else 0
		if _split_sweeps == 12:
			_violate("state", "walking body is %.0fm away from the player's head (body %s head %s origin %s)" % [
				Vector2(apart.x, apart.z).length(), crew.global_position, rig.camera.global_position, rig.global_position])
		if rig.tank != null:
			_violate("state", "on foot but rig still bound to a vehicle")
	else:
		if crew == null:
			_violate("state", "seated without a vehicle (mode=%s vehicle=%s)" % [Game.mode, Game.vehicle])
			return
		if rig.tank != crew:
			_violate("state", "rig.tank differs from current_vehicle")
	var vehicles := _world_vehicles()
	if vehicles.size() > 2:
		_violate("leak", "%d player vehicles in the level: %s" % [vehicles.size(),
			str(vehicles.map(func(n: Node) -> String: return String(n.name)))])
	for v in vehicles:
		_check_finite(v, String(v.name))
	_check_finite(crew, "crew")
	var p := crew.global_position
	var t: Terrain = main_inst.terrain
	if p.is_finite():
		if p.y < t.height(p.x, p.z) - 2.5:
			_violate("bounds", "%s below terrain: y=%.1f ground=%.1f" % [crew.name, p.y, t.height(p.x, p.z)])
		var r := Vector2(p.x, p.z).length()
		if r > _radius_limit(crew):
			_violate("bounds", "%s left the arena: r=%.0f limit=%.0f" % [crew.name, r, _radius_limit(crew)])
	var enemies := get_tree().get_nodes_in_group("enemies").size() + get_tree().get_nodes_in_group("planes").size()
	if enemies > 80:
		_violate("leak", "enemy count %d" % enemies)
	for n in get_tree().get_nodes_in_group("enemies") + get_tree().get_nodes_in_group("planes"):
		_check_finite(n, "enemy")
	var proj: Projectiles = main_inst.projectiles
	if proj and is_instance_valid(proj):
		if proj._active.size() > 250:
			_violate("leak", "%d live projectiles" % proj._active.size())
		for shot in proj._active:
			if not (shot.pos as Vector3).is_finite() or not (shot.vel as Vector3).is_finite():
				_violate("nan", "projectile kind %d" % shot.kind)
				break
	var conns := _connections()
	if conns > int(_baseline.get("conns", 0)) + 40:
		_violate("leak", "%d autoload signal connections in a level" % conns)

func _check_finite(n: Node, what: String) -> void:
	if n == null or not is_instance_valid(n) or not (n is Node3D) or not n.is_inside_tree():
		return
	var x: Transform3D = (n as Node3D).global_transform
	if not (x.origin.is_finite() and x.basis.x.is_finite() and x.basis.y.is_finite() and x.basis.z.is_finite()):
		_violate("nan", "%s transform is not finite" % what)

func _connections() -> int:
	var n := 0
	for obj: Object in [Game, NetManager, Sfx]:
		for s in obj.get_signal_list():
			n += obj.get_signal_connection_list(s.name).size()
	return n

func _snapshot() -> Dictionary:
	var sfx_children := Sfx.get_child_count()
	return {
		"conns": _connections(),
		# Sfx.play_ui() parks short-lived players under the autoload.
		"nodes": get_tree().get_node_count() - sfx_children,
		"sfx": sfx_children,
		"orphans": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
	}

func _check_menu_growth() -> void:
	var s := _snapshot()
	if verbose:
		print("[chaos] menu snapshot ", s)
	if s.conns > _baseline.conns:
		_violate("leak", "autoload connections grew %d -> %d across menu cycles" % [_baseline.conns, s.conns])
	if s.nodes > _baseline.nodes + 12:
		_violate("leak", "node count at menu grew %d -> %d" % [_baseline.nodes, s.nodes])
	if s.sfx > _baseline.sfx + 30:
		await _secs(12.0)   # one-shot voices free themselves when they finish
		s = _snapshot()
	if s.sfx > _baseline.sfx + 30:
		_violate("leak", "Sfx children grew %d -> %d" % [_baseline.sfx, s.sfx])
	if s.orphans > _baseline.orphans + 12:
		_violate("leak", "orphan nodes grew %d -> %d" % [_baseline.orphans, s.orphans])

# ---------------------------------------------------------------- menu driving
func _to_menu() -> void:
	_release_all()
	_hand_rest()
	if Game.state != Game.GState.MENU:
		main_inst.to_menu()
	_look_from()
	await _secs(0.4)

func _vehicle_index(id: String) -> int:
	for i in MainMenu.VEHICLES.size():
		if MainMenu.VEHICLES[i][0] == id:
			return i
	return 0

# Press the same button ids a laser click would.
func _configure_board(board: MainMenu, veh: String, level: String, diff: int, mut: String, time_: int, endless: bool) -> void:
	board._press("mode:endless" if endless else "mode:solo")
	if not endless:
		board._press("level:" + level)
	board._press("diff:%d" % diff)
	board._press("mut:" + mut)
	if board.sel_time != time_:
		board.sel_time = (time_ + 2) % 3
		board._press("timecycle")
	var vi := _vehicle_index(veh)
	if board.sel_vehicle != vi:
		board.sel_vehicle = (vi + MainMenu.VEHICLES.size() - 1) % MainMenu.VEHICLES.size()
		board._press("vehcycle")

func _start(veh: String, level: String, diff := 1, mut := "", time_ := 0, endless := false) -> void:
	await _to_menu()
	_configure_board(main_inst.menu, veh, level, diff, mut, time_, endless)
	await _secs(0.1)
	main_inst.menu._press("start")
	await _secs(0.3)
	if not _playing():
		_violate("state", "start button did not start the level")
	if Game.player_lights:
		_violate("state", "a fresh mission starts with the headlights counted as on")

# Pause, pick on the real pause board, press START.
func _pause_and_start(veh: String, level: String, diff: int, mut: String, time_: int, endless: bool) -> void:
	await _tap("left_hand", "menu_button")
	if not Game.paused:
		_violate("state", "menu button did not pause")
		return
	var board: MainMenu = main_inst._pause_lobby
	_configure_board(board, veh, level, diff, mut, time_, endless)
	await _secs(0.2)
	board._press("start")
	await _secs(0.4)
	if _playing() and Game.paused:
		_violate("state", "still paused after START on the pause board")

# Pause board, change only the vehicle.
func _swap_to(veh: String) -> void:
	if not _playing() or Game.paused:
		return
	var wave_before := Game.wave
	var score_before := Game.score
	var level := Game.level_id
	var endless := Game.endless
	var special: bool = Levels.current.has("sphere_world") \
		or Levels.current.get("debug_kitchen_sink", false)
	var same_type: bool = main_inst._current_vehicle_type() == veh   # plain resume
	await _pause_and_start(veh, level, Game.difficulty, Game.mutator, Game.time_of_day, endless)
	if not _playing():
		return
	if not special and Game.alive:
		if Game.level_id != level or Game.endless != endless or Game.wave < wave_before or Game.score < score_before:
			_violate("state", "vehicle swap restarted the mission (endless=%s wave %d->%d score %d->%d)" % [
				endless, wave_before, Game.wave, score_before, Game.score])
		var want := veh
		var got: String = main_inst._current_vehicle_type()
		if got != want:
			_violate("state", "swap asked for %s, got %s" % [want, got])
		_check_targets()
		var mine := _world_vehicles()
		if not same_type and mine.size() > (0 if want == "runner" else 1):
			_violate("leak", "swap to %s left %d player vehicles behind" % [want, mine.size()])

# Everything that hunts or follows the player must point at the live vehicle.
func _check_targets() -> void:
	var crew := _crew()
	for n in main_inst.world.find_children("*", "", true, false):
		if n == rig or rig.is_ancestor_of(n) or n.is_queued_for_deletion() or not ("player" in n):
			continue
		var t: Variant = n.get("player")
		if not is_instance_valid(t) or t != crew:
			_violate("target", "%s still tracks the old vehicle after a swap" % n.get_script().resource_path.get_file())

# ---------------------------------------------------------------- actions
func _a_drive() -> void:
	_set_input("left_hand", "primary", _rand_stick())
	await _secs(rng.randf_range(0.5, 2.0))
	if rng.randf() < 0.7:
		_set_input("left_hand", "primary", Vector2.ZERO)

func _a_aim() -> void:
	_set_input("right_hand", "primary", _rand_stick())
	await _secs(rng.randf_range(0.3, 1.2))
	_set_input("right_hand", "primary", Vector2.ZERO)

func _a_fire() -> void:
	_hand_rest()
	for i in rng.randi_range(1, 4):
		match rng.randi() % 5:
			4: await _tap("right_hand", "ax_button", 0.1)   # quick A: radio
			0: await _tap("right_hand", "grip_click")
			1: await _tap("right_hand", "ax_button", 0.6)
			2: await _tap("right_hand", "by_button", 0.2)
			_:
				var c := _crew()
				if c and c.has_method("stick_fire"):
					c.call("stick_fire")
				elif c is OnFootBody:
					(c as OnFootBody).fire_bazooka()
				await _secs(0.2)

func _controls_in_reach() -> Array:
	var out := []
	if not is_instance_valid(rig.tank):
		return out
	for n in get_tree().get_nodes_in_group("vrcontrols"):
		var c := n as VRControl
		if c and c.enabled and rig.tank.is_ancestor_of(c):
			out.append(c)
	return out

func _a_reach() -> void:
	var controls := _controls_in_reach()
	if controls.is_empty():
		return
	var c: VRControl = controls[rng.randi() % controls.size()]
	var side := "right_hand" if rng.randf() < 0.6 else "left_hand"
	if c.can_grab():
		_move_hand_to(side, c.grab_point())
		await _secs(0.1)
		_set_input(side, "grip", 1.0)
		await _secs(0.1)
		for i in rng.randi_range(2, 6):
			if not is_instance_valid(c):
				break
			_move_hand_to(side, c.grab_point() + Vector3(rng.randf_range(-0.15, 0.15),
				rng.randf_range(-0.15, 0.15), rng.randf_range(-0.15, 0.15)))
			if rng.randf() < 0.3:
				await _trigger(side)
			await _secs(0.15)
		_set_input(side, "grip", 0.0)
	else:
		# poke tip sits ahead of the grip pose; aim the tip at the control
		_move_hand_to(side, c.grab_point(), Vector3(0, -0.01, -0.06))
		await _secs(rng.randf_range(0.15, 0.6))
	await _secs(0.1)
	_hand_rest()
	await _secs(0.1)

func _a_exit() -> void:
	if _on_foot() or not _playing():
		return
	_hand_rest()
	if rng.randf() < 0.5:
		await _trigger("left_hand", 1.3)
	else:
		main_inst.request_exit_vehicle()
	await _secs(0.3)

func _teleport_body(pos: Vector3) -> void:
	var body: OnFootBody = rig.on_foot_body
	if body == null or not is_instance_valid(body):
		return
	body.teleport(Transform3D(body.global_transform.basis, pos))
	body.velocity = Vector3.ZERO

func _a_walk() -> void:
	if not _on_foot():
		return
	_look_from(Basis(Vector3.UP, rng.randf_range(-PI, PI)))
	_set_input("left_hand", "primary", _rand_stick())
	_set_input("right_hand", "primary", Vector2(rng.randf_range(-1, 1), 0) if rng.randf() < 0.3 else Vector2.ZERO)
	for i in rng.randi_range(4, 20):
		if rng.randf() < 0.5:    # arm swing / grapple / climb fodder
			_pose("left_hand", Vector3(rng.randf_range(-0.6, 0), rng.randf_range(0.3, 1.9), rng.randf_range(-0.7, 0.2)))
			_pose("right_hand", Vector3(rng.randf_range(0, 0.6), rng.randf_range(0.3, 1.9), rng.randf_range(-0.7, 0.2)))
		await _secs(0.15)
	_set_input("left_hand", "primary", Vector2.ZERO)
	_set_input("right_hand", "primary", Vector2.ZERO)
	_hand_rest()

func _a_reenter() -> void:
	if not _on_foot():
		return
	var v: Variant = main_inst.current_vehicle
	if not is_instance_valid(v):
		var list := _world_vehicles()
		v = list[0] if not list.is_empty() else null
	if v == null or not is_instance_valid(v) or not v.visible:
		return
	var anchor: Node3D = v.cockpit["seat_anchor"]
	_teleport_body(anchor.global_position + Vector3(0.8, -0.8, 0))
	_hand_rest()
	await _secs(0.2)
	await _tap("right_hand", "by_button", 0.15)
	await _secs(0.2)

func _a_pickup() -> void:
	if not _on_foot():
		return
	var props := []
	for c in main_inst.world.get_children():
		# (a prop already under the map is out of reach for a real player too)
		if c is XRToolsPickable and not c.is_queued_for_deletion() \
				and c.global_position.y > main_inst.terrain.height(c.global_position.x, c.global_position.z) - 3.0:
			props.append(c)
	if props.is_empty():
		return
	var prop: XRToolsPickable = props[rng.randi() % props.size()]
	var side := "right_hand" if rng.randf() < 0.5 else "left_hand"
	_teleport_body(prop.global_position + Vector3(0.4, 0.05, 0.4))
	await _secs(0.2)
	if not is_instance_valid(prop):
		return
	_move_hand_to(side, prop.global_position)
	await _secs(0.25)
	_set_input(side, "grip", 1.0)
	await _secs(0.25)
	for i in rng.randi_range(1, 4):
		# aim anywhere, including straight up and straight down
		var pitch: float = [-PI / 2, PI / 2, rng.randf_range(-1.2, 1.2)][rng.randi() % 3]
		_pose(side, Vector3(0.25, 1.2, -0.4), Basis(Vector3.RIGHT, pitch))
		await _secs(0.1)
		await _trigger(side)
		await _secs(0.3)
	if rng.randf() < 0.7:    # otherwise keep holding it into whatever comes next
		_set_input(side, "grip", 0.0)
	await _secs(0.2)
	_hand_rest()

func _a_look() -> void:
	var pitch: float = [-PI / 2, 0.0, rng.randf_range(-1.3, 1.3)][rng.randi() % 3]
	_look_from(Basis.from_euler(Vector3(pitch, rng.randf_range(-PI, PI), 0)))
	if _on_foot() and rig.on_foot_body and rng.randf() < 0.5:
		rig.on_foot_body.fire_bazooka()
	await _secs(0.3)

func _a_pause() -> void:
	if not _playing():
		return
	await _tap("left_hand", "menu_button")
	await _secs(rng.randf_range(0.2, 1.0))
	if Game.paused and rng.randf() < 0.3 and main_inst._pause_lobby:
		main_inst._pause_lobby._press(["viewtoggle", "helptoggle", "turntoggle", "sprinttoggle", "howto"][rng.randi() % 5])
		await _secs(0.2)
	if Game.paused:
		await _tap("left_hand", "menu_button")

func _a_swap() -> void:
	await _swap_to(MainMenu.VEHICLES[rng.randi() % MainMenu.VEHICLES.size()][0])

func _a_view() -> void:
	await _tap("right_hand", "primary_click")

func _a_reset() -> void:
	if not _playing():
		return
	if rng.randf() < 0.5:
		await _tap("left_hand", "primary_click")
	else:
		await _tap("left_hand", "by_button", 1.2)
	await _secs(0.3)

func _a_death() -> void:
	var c := _crew()
	if c == null or not c.has_method("take_damage") or not Game.alive:
		return
	for i in 20:
		if not Game.alive or not is_instance_valid(c):
			break
		c.call("take_damage", 999.0, c.global_position)
		await _secs(0.1)
	await _secs(rng.randf_range(0.2, 1.5))
	match rng.randi() % 4:
		0:
			await _tap("left_hand", "primary_click")
		1:
			if _playing() and is_instance_valid(main_inst.current_vehicle) and main_inst.current_vehicle is PlayerTank:
				main_inst.current_vehicle.cockpit["controls"]["restart"].value_changed.emit(1.0)
		2:
			await _a_pause()
			await _secs(4.5)
		_:
			await _secs(4.5)
			if not Game.alive and Game.state != Game.GState.MENU:
				_violate("state", "dead in SOLO but never returned to the menu (paused=%s alive=%s state=%s mode=%s serial=%s)" % [
					Game.paused, Game.alive, Game.state, Game.mode, main_inst._mission_serial])
	await _secs(0.3)

func _a_waves() -> void:
	for round_ in rng.randi_range(1, 4):
		var em := _enemy_manager()
		if em == null:
			return
		em._between = minf(em._between, 0.1)
		await _secs(0.6)
		for n in get_tree().get_nodes_in_group("enemies") + get_tree().get_nodes_in_group("planes"):
			if is_instance_valid(n) and n.has_method("take_damage"):
				n.take_damage(999999.0, n.global_position)
		await _secs(0.4)

func _a_weather() -> void:
	var w: Weather = get_tree().get_first_node_in_group("weather")
	if w == null:
		return
	match rng.randi() % 3:
		0: w.start_disaster(["tornado", "volcano", "hurricane"][rng.randi() % 3])
		1: w.force_storm(rng.randf_range(1.0, 2.0), rng.randf_range(2.0, 6.0))
		_: w.force_fog(rng.randf_range(2.0, 5.0))
	await _secs(rng.randf_range(0.5, 2.0))

func _a_leave() -> void:
	# the cockpit's own menu switch, or the main API the pause board ends in
	if _playing() and not _on_foot() and main_inst.current_vehicle is PlayerTank:
		main_inst.current_vehicle.cockpit["controls"]["menu_switch"].flip()
		await _secs(0.4)

func _a_idle() -> void:
	await _secs(rng.randf_range(0.5, 2.5))

func _random_action() -> void:
	var table := [
		[_a_drive, 12], [_a_aim, 6], [_a_fire, 10], [_a_idle, 4], [_a_look, 3], [_a_view, 3],
		[_a_pause, 3], [_a_swap, 4], [_a_waves, 4], [_a_weather, 3], [_a_reset, 2], [_a_death, 2],
	]
	if _on_foot():
		table += [[_a_walk, 16], [_a_pickup, 12], [_a_reenter, 5]]
	else:
		table += [[_a_reach, 12], [_a_exit, 5], [_a_leave, 1]]
	var total := 0
	for e in table:
		total += e[1]
	var roll := rng.randi() % total
	for e in table:
		roll -= e[1]
		if roll < 0:
			var fn: Callable = e[0]
			_ctx = _ctx.get_slice(" /", 0) + " /" + String(fn.get_method())
			if verbose:
				print("[chaos]   ", _ctx, " on_foot=", _on_foot(), " paused=", Game.paused)
			await fn.call()
			_release_all()
			_drain_errors()
			return

# ---------------------------------------------------------------- random episodes
func _episodes() -> void:
	var combos := []
	for v in MainMenu.VEHICLES:
		for l in Levels.ORDER:
			if (only_vehicle == "" or v[0] == only_vehicle) and (only_level == "" or l == only_level):
				combos.append([v[0], l])
	# order depends on the seed; each episode's actions depend only on (seed, combo)
	var order := RandomNumberGenerator.new()
	order.seed = seed_
	for i in range(combos.size() - 1, 0, -1):
		var j := order.randi() % (i + 1)
		var tmp: Array = combos[i]
		combos[i] = combos[j]
		combos[j] = tmp
	if max_episodes >= 0:
		combos = combos.slice(0, max_episodes)
	var n := 0
	for combo in combos:
		n += 1
		await _episode(combo[0], combo[1], n, combos.size())

func _episode(veh: String, level: String, n: int, total: int) -> void:
	var key := "%d/%s/%s" % [seed_, veh, level]
	rng.seed = hash(key)
	Game.rng.seed = hash(key) + 1
	var diff := rng.randi() % 3
	var mut: String = MainMenu.MUTATORS[rng.randi() % MainMenu.MUTATORS.size()][0] if rng.randf() < 0.45 else ""
	var time_ := rng.randi() % 3
	var endless := rng.randf() < 0.12
	var cfg := "veh=%s level=%s diff=%d mut=%s time=%d%s" % [veh, level, diff, mut, time_, " endless" if endless else ""]
	_ctx = "ep %d/%d %s" % [n, total, cfg]
	print("[chaos] ", _ctx, "  t=%.0fs" % ((Time.get_ticks_msec() - _start_ms) / 1000.0))
	Game.third_person = false
	await _start(veh, level, diff, mut, time_, endless)
	for i in steps_per_episode:
		if Game.state == Game.GState.MENU:
			await _start(veh, level, diff, mut, time_, endless)
		await _random_action()
	_ctx = "ep %d/%d %s / menu" % [n, total, cfg]
	await _to_menu()
	_check_menu_growth()

# ---------------------------------------------------------------- scripted coverage
# Things a random walk only sometimes hits, run every time.
func _calm() -> void:
	# No waves and no ambient hazards: any damage after this is the player's own gear.
	var em := _enemy_manager()
	if em:
		em.process_mode = Node.PROCESS_MODE_DISABLED
		for c in em.get_children():
			c.queue_free()
	for c in main_inst.world.get_children():
		if c is Npc.Creeper or c is Npc.GiantBaby:
			c.queue_free()
	for c in main_inst.world.find_children("LavaEruptions", "", true, false):
		c.process_mode = Node.PROCESS_MODE_DISABLED
	await _secs(0.1)

func _scripted() -> void:
	rng.seed = seed_
	Game.rng.seed = seed_ + 7
	await _s_spawns()
	await _s_exits()
	await _s_eject()
	await _s_swaps()
	await _s_pause_cases()
	await _s_arena()
	await _s_preview()
	await _s_ambience()
	await _s_boss()
	await _s_foot_hazards()
	await _s_lights()
	await _s_overhead()
	await _s_radio()
	await _s_turnback()

# Standing still right after spawn must not hurt, on any level, in any vehicle.
func _s_spawns() -> void:
	for level in Levels.ORDER:
		for veh in ["tank", "jeep", "runner", "heli", "plane", "boat"]:
			_ctx = "scripted spawn %s on %s" % [veh, level]
			await _start(veh, level)
			await _secs(2.5)
			# (the debug level surrounds the spawn with live enemies on purpose)
			if Game.hp < Game.MAX_HP and not Levels.current.get("debug_kitchen_sink", false):
				_violate("spawn", "%s on %s hurt while idle at spawn: hp=%.0f" % [veh, level, Game.hp])
			var c := _crew()
			if c and veh in ["tank", "jeep", "runner"] and level != "moon":
				var p := c.global_position
				var floor_y: float = float(Levels.current.get("lava_y", -1.6)) + 0.4
				if main_inst.terrain.height(p.x, p.z) < floor_y:
					_violate("spawn", "%s on %s spawns in water or lava (ground %.1f)" % [veh, level,
						main_inst.terrain.height(p.x, p.z)])
			await _to_menu()
	_check_menu_growth()

# exit -> walk -> re-enter -> drive, for every vehicle with a hatch
func _s_exits() -> void:
	for veh in ["tank", "jeep", "boat", "heli"]:
		_ctx = "scripted exit %s" % veh
		await _start(veh, "outdoor")
		await _calm()
		if veh == "heli":
			# no hatch lever: sink to the deck first, or it ejects on a chute
			_set_input("left_hand", "primary", Vector2(0, -1))
			await _secs(7.0)
			_release_all()
		else:
			_set_input("left_hand", "primary", Vector2(0, 1))
			await _secs(1.0)
		# exit with the stick still held: the abandoned vehicle must stop
		main_inst.request_exit_vehicle()
		var v: Node3D = main_inst.current_vehicle
		_release_all()
		await _secs(2.0)
		var at := v.global_position
		await _secs(3.0)
		if veh != "heli" and Vector2(v.global_position.x - at.x, v.global_position.z - at.z).length() > 6.0:
			_violate("exit", "abandoned %s keeps driving (%.0fm in 3s)" % [veh, v.global_position.distance_to(at)])
		if not _on_foot():
			_violate("exit", "%s: exit did not put the player on foot" % veh)
			continue
		await _a_walk()
		await _a_pickup()
		_release_all()
		await _a_reenter()
		if _on_foot():
			_violate("exit", "could not climb back into the %s" % veh)
		await _a_drive()
		_release_all()
		# die on foot, respawn on foot
		main_inst.request_exit_vehicle()
		await _secs(0.5)
		_teleport_body(Vector3(60, main_inst.terrain.height(60, 20) + 0.2, 20))
		await _secs(0.5)
		await _tap("left_hand", "primary_click")
		await _secs(0.5)
		var sp: Vector2 = main_inst.terrain.spawn
		var body: OnFootBody = rig.on_foot_body
		if body and Vector2(body.global_position.x - sp.x, body.global_position.z - sp.y).length() > 8.0:
			_violate("exit", "reset on foot did not return the player to spawn (at %.0f,%.0f)" % [
				body.global_position.x, body.global_position.z])
		# a disabled on-foot body must not soak damage once you are seated again
		await _a_reenter()
		if not _on_foot() and rig.on_foot_body:
			var hp_before := Game.hp
			rig.on_foot_body.take_damage(10.0, rig.on_foot_body.global_position)
			if Game.hp < hp_before:
				_violate("exit", "the parked on-foot body still takes damage while seated")
		# held item across a level teardown
		main_inst.request_exit_vehicle()
		await _secs(0.3)
		await _a_pickup()
		_set_input("right_hand", "grip", 1.0)
		await _to_menu()
		_check_menu_growth()

# bail out, land, and nobody pays for the empty aircraft
func _s_eject() -> void:
	for combo in [["plane", "outdoor"], ["biplane", "town"], ["heli", "mudpit"], ["plane", "volcano"]]:
		_ctx = "scripted eject %s on %s" % combo
		await _start(combo[0], combo[1])
		await _calm()
		if combo[0] == "heli":
			await _secs(1.5)
		main_inst.request_exit_vehicle()
		await _secs(1.0)
		if not (main_inst.current_vehicle is PlayerParachute):
			_violate("eject", "%s: no parachute" % combo[0])
			continue
		await _trigger("right_hand", 0.2)
		var waited := 0.0
		while not _on_foot() and waited < 60.0:
			await _secs(1.0)
			waited += 1.0
		if not _on_foot():
			_violate("eject", "%s: never landed" % combo[0])
			continue
		# a chute can legitimately put you down in lava; only the aircraft is on trial
		var pad: Vector2 = main_inst.terrain.spawn
		_teleport_body(Vector3(pad.x, main_inst.terrain.height(pad.x, pad.y) + 0.2, pad.y))
		Game.hp = Game.MAX_HP
		await _secs(0.5)
		var hp := Game.hp
		await _secs(30.0)
		if Game.hp < hp - 0.5:
			_violate("eject", "%s: abandoned aircraft hurt the player (%.0f -> %.0f)" % [combo[0], hp, Game.hp])
		await _to_menu()
	_check_menu_growth()

# pause -> swap with enemies and NPCs alive, through every vehicle
func _s_swaps() -> void:
	for level in ["outdoor", "babyroom", "beach"]:
		_ctx = "scripted swaps on %s" % level
		await _start("tank", level)
		var em := _enemy_manager()
		if em:
			em._between = 0.1
		await _secs(2.0)
		for veh in ["jeep", "plane", "heli", "boat", "biplane", "runner", "tank"]:
			_ctx = "scripted swap to %s on %s" % [veh, level]
			Game.hp = Game.MAX_HP
			await _swap_to(veh)
			await _secs(3.0)
		# swap while on foot, and while under a parachute
		_ctx = "scripted swap on foot %s" % level
		Game.hp = Game.MAX_HP
		main_inst.request_exit_vehicle()
		await _secs(0.5)
		await _swap_to("jeep")
		await _secs(1.0)
		_ctx = "scripted swap under a chute %s" % level
		Game.hp = Game.MAX_HP
		await _swap_to("plane")
		main_inst.request_exit_vehicle()
		await _secs(1.0)
		await _swap_to("tank")
		await _secs(2.0)
		await _to_menu()
	_check_menu_growth()

func _s_pause_cases() -> void:
	_ctx = "scripted pause in endless"
	await _start("tank", "outdoor", 1, "", 0, true)
	Game.add_score(123)
	await _swap_to("jeep")
	await _to_menu()
	_ctx = "scripted pause during the death beat"
	await _start("tank", "outdoor")
	var c := _crew()
	c.call("take_damage", 9999.0, c.global_position)
	await _secs(1.0)
	await _tap("left_hand", "menu_button")
	await _secs(5.0)
	if Game.state == Game.GState.MENU:
		var boards := get_tree().get_nodes_in_group("menu").size()
		if boards != 1:
			_violate("pause", "death while paused left %d menu boards in the hangar" % boards)
	await _to_menu()
	_ctx = "scripted endless travel"
	await _start("tank", "outdoor", 1, "", 0, true)
	var first := Game.level_id
	for i in 8:
		var em := _enemy_manager()
		if em == null or Game.level_id != first:
			break
		em._between = minf(em._between, 0.1)
		await _secs(0.8)
		for e in get_tree().get_nodes_in_group("enemies") + get_tree().get_nodes_in_group("planes"):
			e.take_damage(999999.0, e.global_position)
		await _secs(0.5)
	if Game.level_id == first:
		_violate("endless", "never travelled after clearing waves")
	else:
		# arriving with wave 3 banked must not count as this map's three waves
		await _secs(1.0)
		var second := Game.level_id
		var score := Game.score
		var wave := Game.wave
		await _calm_waves()
		if Game.level_id != second or Game.score > score + 250 or Game.wave > wave + 1:
			_violate("endless", "hopped again without clearing anything (%s->%s score %d->%d wave %d->%d)" % [
				second, Game.level_id, score, Game.score, wave, Game.wave])
	for id in Levels.tour_levels():
		var cfg: Dictionary = Levels.get_config(id)
		if cfg.get("no_waves", false) or cfg.get("debug_kitchen_sink", false):
			_violate("endless", "tour can pick %s, which has no waves" % id)
	await _to_menu()
	_ctx = "scripted endless travel on foot"
	await _start("tank", "outdoor", 1, "", 0, true)
	main_inst.exit_vehicle()
	await _secs(0.5)
	main_inst.endless_travel()
	await _secs(2.0)
	await _to_menu()
	_check_menu_growth()

# let the spawner run for 25 s without killing anything, damage-free
func _calm_waves() -> void:
	for i in 25:
		Game.hp = Game.MAX_HP
		await _secs(1.0)

# full throttle at the edge of the world
func _s_arena() -> void:
	for combo in [["tank", "outdoor"], ["jeep", "outdoor"], ["jeep", "gym"], ["boat", "island"],
			["heli", "island"], ["heli", "gym"], ["runner", "outdoor"], ["runner", "gym"], ["plane", "babyroom"]]:
		_ctx = "scripted arena edge %s on %s" % combo
		await _start(combo[0], combo[1])
		await _calm()
		var c := _crew()
		var r: float = main_inst.terrain.arena_radius - 4.0
		# every vehicle faces -Z at spawn, so start at the north edge
		var pos := Vector3(0, 0, -r)
		pos.y = main_inst.terrain.height(pos.x, pos.z) + 0.3
		if combo[0] == "runner":
			_teleport_body(pos)
		elif combo[0] != "plane":
			if combo[0] == "heli":
				pos.y += 20.0
			c.global_position = pos
		if combo[0] == "tank":
			c.call("quick_start")
			await _secs(1.6)
		_set_input("left_hand", "primary", Vector2(0, 1))
		_set_input("right_hand", "primary", Vector2(0, 1) if combo[0] == "heli" else Vector2.ZERO)
		await _secs(14.0 if combo[0] == "plane" else 9.0)
		_release_all()
		await _to_menu()
	_check_menu_growth()

# the hangar turntable must keep its vehicle on the turntable
func _s_preview() -> void:
	_ctx = "scripted hangar preview"
	await _to_menu()
	for i in MainMenu.VEHICLES.size():
		_ctx = "scripted hangar preview %s" % MainMenu.VEHICLES[i][0]
		main_inst.menu._press("vehcycle")
		await _secs(2.5)
		for c in main_inst._disp_root.get_children():
			if not c.is_queued_for_deletion() and (c as Node3D).position.length() > 0.6:
				_violate("preview", "%s preview drifted %.1fm off the turntable" % [
					MainMenu.VEHICLES[main_inst.menu.sel_vehicle][0], (c as Node3D).position.length()])
	await _to_menu()

# lava and the fall net act on the walking player, not on the vehicle left behind
func _s_foot_hazards() -> void:
	_ctx = "scripted on-foot hazards"
	await _start("tank", "volcano")
	await _calm()
	main_inst.request_exit_vehicle()
	await _secs(1.0)
	var t: Terrain = main_inst.terrain
	var pit := Vector3.ZERO
	for i in 400:
		var a := i * 0.37
		var p := Vector3(cos(a), 0, sin(a)) * (20.0 + i * 0.2)
		if t.height(p.x, p.z) < float(Levels.current["lava_y"]) - 1.0:
			pit = p
			break
	pit.y = t.height(pit.x, pit.z) + 0.3
	_teleport_body(pit)
	var hp := Game.hp
	await _secs(2.0)
	if Game.hp > hp - 1.0 and Game.alive:
		_violate("foot", "standing in lava on foot costs nothing (hp %.0f)" % Game.hp)
	Game.hp = Game.MAX_HP
	_teleport_body(Vector3(0, -80, 40))
	await _secs(1.5)
	var body: OnFootBody = rig.on_foot_body
	if body and body.global_position.y < -20.0:
		_violate("foot", "fell out of the world on foot and was not recovered")
	await _to_menu()

# headlights on in one mission must not leave the next one "lit"
func _s_lights() -> void:
	_ctx = "scripted headlights"
	await _start("tank", "outdoor", 1, "", 2)
	main_inst.current_vehicle.cockpit["controls"]["battery"].flip()
	main_inst.current_vehicle.cockpit["controls"]["lights"].flip()
	await _secs(0.3)
	await _start("tank", "outdoor", 1, "", 2)
	await _to_menu()

# the radio speaker lives in a cockpit; the station outlives it
func _s_radio() -> void:
	_ctx = "scripted radio without a tank cockpit"
	await _start("tank", "outdoor")
	Sfx.set_radio_station(0)
	await _tap("right_hand", "ax_button")     # A tap: next station (DAD FM)
	await _start("jeep", "outdoor")
	await _secs(3.0)
	for i in Sfx.STATIONS.size():
		await _tap("right_hand", "ax_button")
		await _secs(0.6)
	await _to_menu()
	Sfx.set_radio_station(0)

# things on the ground must not reach an aircraft far overhead
func _s_overhead() -> void:
	_ctx = "scripted flying over the baby"
	await _start("heli", "babyroom")
	await _calm_waves_off()
	var babies: Array = main_inst.world.get_children().filter(func(n: Node) -> bool: return n is Npc.GiantBaby)
	if babies.is_empty():
		_violate("boss", "no giant baby in the baby room")
	else:
		var heli: Node3D = main_inst.current_vehicle
		for i in 30:
			heli.global_position = babies[0].global_position + Vector3(0, 70, 0)
			await _secs(0.1)
		if Game.hp < Game.MAX_HP:
			_violate("boss", "the baby hurt a helicopter 70m up (hp %.0f)" % Game.hp)
	_ctx = "scripted run over a gunner"
	await _start("tank", "outdoor")
	await _calm()
	var em := _enemy_manager()
	em.process_mode = Node.PROCESS_MODE_INHERIT
	em._running = false
	var g := EnemyLight.Gunner.new(main_inst.terrain, main_inst.projectiles, main_inst.current_vehicle)
	em.add_child(g)
	g.global_position = main_inst.current_vehicle.global_position
	await _secs(0.5)
	await _to_menu()

# waves off, level actors left in place
func _calm_waves_off() -> void:
	var em := _enemy_manager()
	if em:
		em.process_mode = Node.PROCESS_MODE_DISABLED
		for c in em.get_children():
			c.queue_free()
	await _secs(0.1)

# a plane flying off any side of the map must be steered home
func _s_turnback() -> void:
	_ctx = "scripted plane turn-back"
	await _start("plane", "outdoor")
	await _calm()
	var plane: Node3D = main_inst.current_vehicle
	for out in [Vector3.RIGHT, Vector3.LEFT, Vector3.FORWARD, Vector3.BACK]:
		Game.hp = Game.MAX_HP
		plane.global_position = out * 310.0 + Vector3(0, 90, 0)
		plane.global_basis = Basis.looking_at(out)
		plane.speed = 45.0
		var far := 0.0
		for i in 60:
			await _secs(0.2)
			far = maxf(far, Vector2(plane.global_position.x, plane.global_position.z).length())
		if far > 380.0 or Vector2(plane.global_position.x, plane.global_position.z).length() > 310.0:
			_violate("bounds", "plane heading %s off the map was not turned back (got to %.0f)" % [out, far])
	await _to_menu()

# reset must not delete the Baby Room boss, dead or alive
func _s_boss() -> void:
	_ctx = "scripted boss reset"
	await _start("tank", "babyroom")
	for killed in [false, true]:
		var babies: Array = main_inst.world.get_children().filter(func(n: Node) -> bool: return n is Npc.GiantBaby)
		if babies.size() != 1:
			_violate("boss", "%d giant babies in the baby room" % babies.size())
			break
		if killed:
			babies[0].take_damage(999999.0, babies[0].global_position)
			await _secs(2.0)
		Game.hp = Game.MAX_HP
		await _tap("left_hand", "primary_click")
		await _secs(0.5)
		var after: Array = main_inst.world.get_children().filter(func(n: Node) -> bool:
			return n is Npc.GiantBaby and not n.is_queued_for_deletion())
		if after.size() != 1 or not after[0].is_in_group("enemies") or after[0].hp < Tune.v("baby_hp"):
			_violate("boss", "reset lost the giant baby (killed first: %s)" % killed)
	await _to_menu()

# weather and hit flashes must hand the shared Environment back as they found it
func _s_ambience() -> void:
	_ctx = "scripted weather"
	await _start("tank", "volcano", 1, "", 1)
	await _calm()
	var env: Environment = main_inst.env
	var sun: DirectionalLight3D = main_inst.sun
	var before := [sun.light_energy, env.ambient_light_energy, env.fog_depth_end, env.fog_light_color, env.fog_sky_affect]
	var w: Weather = get_tree().get_first_node_in_group("weather")
	w.force_fog(1.0)
	await _until_clear(w)
	_compare_ambience("fog bank", before)
	w = get_tree().get_first_node_in_group("weather")
	w.force_storm(1.0, 6.0)
	await _secs(14.0)    # 12 s build-up, now in the storm proper
	var lit: float = sun.light_energy
	w._lightning()
	await _secs(0.05)
	if sun.light_energy < lit + 1.0:
		_violate("weather", "lightning flash is overwritten on the next frame")
	await _until_clear(w)
	_compare_ambience("storm", before)
	w.force_fog(30.0)
	await _secs(11.0)
	await _start("tank", "outdoor")
	if not is_equal_approx(main_inst.env.fog_sky_affect, before[4]):
		_violate("weather", "fog sky affect leaks into the next level (%.2f)" % main_inst.env.fog_sky_affect)
	main_inst.fx.explosion(Vector3(0, 1, 80), true, Vector3.ZERO)
	await _secs(0.02)
	await _to_menu()
	if not is_equal_approx(main_inst.env.tonemap_exposure, 1.0):
		_violate("weather", "hit flash exposure stuck at %.2f after leaving" % main_inst.env.tonemap_exposure)
	_check_menu_growth()

func _until_clear(w: Weather) -> void:
	for i in 60:
		await _secs(1.0)
		if not is_instance_valid(w) or w.state == Weather.SkyState.CLEAR:
			return
	_violate("weather", "sky never cleared")

func _compare_ambience(what: String, before: Array) -> void:
	var env: Environment = main_inst.env
	var now := [main_inst.sun.light_energy, env.ambient_light_energy, env.fog_depth_end, env.fog_light_color, env.fog_sky_affect]
	var names := ["sun energy", "ambient energy", "fog end", "fog colour", "fog sky affect"]
	for i in now.size():
		var same: bool
		if now[i] is Color:
			same = (now[i] as Color).is_equal_approx(before[i])
		else:
			same = absf(now[i] - before[i]) < 0.03 * maxf(absf(before[i]), 1.0)
		if not same:
			_violate("weather", "%s left %s at %s (level had %s)" % [what, names[i], now[i], before[i]])
