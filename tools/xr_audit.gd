# Readback for external XRSim input. Never synthesizes gameplay hand input.
# Run this scene with -- --xr-audit --simshot. Isolate APPDATA for each run.
extends Node3D

var main: Node3D
var elapsed := 0.0
var samples := 0

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	main = load("res://scenes/main.tscn").instantiate()
	main.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(main)

func _process(delta: float) -> void:
	elapsed += delta
	if elapsed < 0.2:
		return
	elapsed = 0.0
	samples += 1
	_take_command()
	var state := {"sample": samples, "state": Game.state, "paused": Game.paused,
		"fps": Engine.get_frames_per_second(), "draws": Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME),
		"vehicle": Game.vehicle, "level": Game.level_id, "command": _last_command,
		"cpu_ms": Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
		"prims": Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)}
	state.merge({"hp": Game.hp, "alive": Game.alive, "score": Game.score, "wave": Game.wave, "on_foot": Game.player_mode == Game.PlayerMode.ON_FOOT,
		"notice": main.hud.notice_text(), "enemies": get_tree().get_nodes_in_group("enemies").size() + get_tree().get_nodes_in_group("planes").size()})
	if is_instance_valid(main.current_vehicle):
		state["at"] = _vec(main.current_vehicle.global_position)
	if main.rig is XRRig:
		var rig: XRRig = main.rig
		state["eye"] = _vec(rig.camera.global_position)
		state["calibrated"] = rig._calibrated
		state["hands"] = {}
		for hand: XRRig.XRHand in [rig.hand_l, rig.hand_r]:
			state["hands"][String(hand.tracker)] = {"position": _vec(hand.hand_pos()),
				"controller": hand.uses_controller(), "tracked": hand.interaction_tracked(),
				"grip": hand.effective_grip(), "trigger": hand.effective_trigger(),
				"holding": str(hand.holding.get_path()) if is_instance_valid(hand.holding) else ""}
	if is_instance_valid(main.player):
		var tank: PlayerTank = main.player
		state["tank"] = {"battery": tank.battery_on, "fuel": tank.fuel_on,
			"engine": tank.engine_on, "gear": tank.gear, "ammo": tank.ammo, "loaded": tank.loaded,
			"speed": tank._spd, "turret": tank.turret.rotation.y, "thermal_updates": tank._thermal_updates,
			"physics_frames": Engine.get_physics_frames()}
		state["controls"] = {}
		for key: String in tank.cockpit["controls"]:
			var control: VRControl = tank.cockpit["controls"][key]
			var point := control.grab_point()
			var entry := {"point": _vec(point), "enabled": control.enabled, "path": str(control.get_path())}
			if main.rig is XRRig:
				entry["view"] = _vec(main.rig.camera.to_local(point))
			if control is VRControl.Lever or control is VRControl.Knob or control is VRControl.SteeringWheel:
				entry["value"] = control.value
			elif control is VRControl.TwoAxisGrip:
				entry["deflection"] = [control.deflection.x, control.deflection.y]
			elif control is VRControl.ToggleSwitch:
				entry["on"] = control.on
			elif control is VRControl.SafetyCover:
				entry["open"] = control.open
			elif control is VRControl.PushButton:
				entry["down"] = control.is_down
			state["controls"][key] = entry
	var file := FileAccess.open("user://xr_audit.json", FileAccess.WRITE)
	if file:
		file.store_string(JSON.stringify(state))

# Mission selection only, for tours across vehicles and battlefields: write
# {"id": n, "vehicle": "jeep", "level": "city", "time": 0} or {"id": n, "menu": true}
# to user://xr_command.json. Hand input still comes only from the simulator.
# {"id": n, "wave": 5} sends in that wave now; {"id": n, "lineup": true} parks one of
# each enemy in front of the player, holding fire, to look at.
var _last_command := 0

func _take_command() -> void:
	const PATH := "user://xr_command.json"
	if not FileAccess.file_exists(PATH):
		return
	var cmd = JSON.parse_string(FileAccess.get_file_as_string(PATH))
	if not (cmd is Dictionary) or int(cmd.get("id", 0)) == _last_command:
		return
	_last_command = int(cmd.get("id", 0))
	if cmd.has("wave"):
		var em := get_tree().get_first_node_in_group("enemy_manager") as EnemyManager
		for n in get_tree().get_nodes_in_group("enemies") + get_tree().get_nodes_in_group("planes"):
			n.queue_free()
		em.wave = int(cmd["wave"]) - 1
		em._between = 0.0
		return
	if cmd.has("lineup"):
		_lineup()
		return
	if Game.paused:
		Game.set_paused(false)
	if main.menu == null:
		main.to_menu()
	if cmd.get("menu", false):
		return
	Game.vehicle = str(cmd.get("vehicle", "tank"))
	Game.time_of_day = int(cmd.get("time", 0))
	main.menu.start_requested.emit(Game.Mode.SOLO, str(cmd.get("level", "outdoor")), 1, "")

func _lineup() -> void:
	var v: Node3D = main.current_vehicle
	var t: Terrain = main.terrain
	var boss := EnemyTank.new(t, main.projectiles, main.fx, v)
	boss.commander = true
	var things: Array[Node3D] = [EnemyTank.new(t, main.projectiles, main.fx, v), boss,
		EnemyLight.Jeep.new(t, main.projectiles, main.fx, v), EnemyLight.Gunner.new(t, main.projectiles, v),
		EnemyLight.Mortar.new(t, main.projectiles, main.fx, v), EnemyPlane.new(t, main.projectiles, main.fx, v)]
	for i in things.size():
		main.world.add_child(things[i])
		things[i].set_physics_process(false)
		var p := v.global_position - v.global_basis.z * 16.0 + v.global_basis.x * (i * 5.0 - 13.0)
		things[i].global_position = Vector3(p.x, t.height(p.x, p.z) + (6.0 if things[i] is EnemyPlane else 0.05), p.z)
		things[i].rotation.y = 0.6

func _vec(v: Vector3) -> Array[float]:
	return [v.x, v.y, v.z]
