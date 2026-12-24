# Menu, pause board and mission-lifecycle regressions, against the real main.tscn.
# Run through tools/run_checks.py --only ui
extends Node3D

var main: Node3D
var _failures := 0


func _check(label: String, ok: bool, detail: String = "") -> void:
	if not ok:
		_failures += 1
	print("[ui] %s: %s%s" % [label, "PASS" if ok else "FAIL", ("  (%s)" % detail) if detail else ""])


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	main = load("res://scenes/main.tscn").instantiate()
	main.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(main)
	var deadline := Time.get_ticks_msec() + 20000
	while main.menu == null and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	_check_layout(main.menu, "hangar")
	await _check_preview_vehicles()
	await _check_pause_board()
	await _check_death_then_pause()
	await _check_setup_restored()
	await _check_records()
	await _check_feedback()
	await _check_spawns()
	await _check_log_switch()
	print("[ui] %d failure(s)" % _failures)
	get_tree().paused = false
	get_tree().quit(1 if _failures else 0)


# No two buttons overlap, and none hangs off the board.
func _check_layout(menu: MainMenu, where: String) -> void:
	var problems: Array[String] = []
	var rects := []
	for b in menu._buttons:
		var r := Rect2(b.pos - b.size / 2.0, b.size)
		if r.position.x < -MainMenu.PANEL_W / 2.0 or r.end.x > MainMenu.PANEL_W / 2.0 \
				or r.position.y < -MainMenu.PANEL_H / 2.0 or r.end.y > MainMenu.PANEL_H / 2.0:
			problems.append("%s off the board" % b.id)
		for other in rects:
			if r.intersects(other[1]):
				problems.append("%s overlaps %s" % [b.id, other[0]])
		rects.append([b.id, r])
	_check("%s menu buttons fit without overlap" % where, problems.is_empty(), ", ".join(problems))


func _check_preview_vehicles() -> void:
	for i in MainMenu.VEHICLES.size():
		var vid: String = MainMenu.VEHICLES[i][0]
		main._display_vehicle(vid)
		await _wait(0.8)
		var live: Array = main._disp_root.get_children().filter(func(c): return not c.is_queued_for_deletion())
		var still: bool = live.size() == 1 and (live[0] as Node3D).visible \
			and (live[0] as Node3D).position.length() < 0.5
		_check("hangar preview of %s stays on its turntable" % vid, still,
			"%d live node(s)%s" % [live.size(), (", at " + str((live[0] as Node3D).position)) if live.size() == 1 else ""])


func _start(level := "outdoor", vehicle := "tank") -> void:
	if main.menu == null:
		main.to_menu()
		await _wait(0.3)
	Game.vehicle = vehicle
	main.menu.start_requested.emit(Game.Mode.SOLO, level, 1, "")
	await _wait(1.0)


func _check_pause_board() -> void:
	await _start()
	Game.set_paused(true)
	await get_tree().process_frame
	await get_tree().process_frame
	var board: MainMenu = main._pause_lobby
	_check("pausing shows the board", board != null)
	if board == null:
		return
	var cam: Node3D = main.rig.get("camera")
	var dist := board.global_position.distance_to(cam.global_position)
	_check("pause board sits inside the cockpit", dist < 1.0, "%.2f m" % dist)
	_check_layout(board, "pause")
	_check("START reads RESUME when nothing changed", _start_label(board) == "RESUME", _start_label(board))
	board.sel_vehicle = 1
	board._refresh_selection()
	_check("START reads SWAP VEHICLE after picking another", _start_label(board) == "SWAP VEHICLE", _start_label(board))
	board.sel_level = "city"
	board._refresh_selection()
	_check("START reads NEW MISSION after picking another field", _start_label(board) == "NEW MISSION", _start_label(board))
	var on_top := true
	for child in board.get_children():
		if child is Label3D and not child.no_depth_test:
			on_top = false
	_check("pause board text draws over the cockpit", on_top)
	board._press("hangar")
	await _wait(0.6)
	_check("QUIT TO HANGAR returns to the menu", Game.state == Game.GState.MENU and main.menu != null)
	_check("...and leaves nothing paused behind",
		not get_tree().paused and not Game.paused and main._pause_lobby == null)


func _start_label(board: MainMenu) -> String:
	for b in board._buttons:
		if b.id == "start":
			return b.label.text
	return "?"


# Die, then open the pause board inside the four-second return delay.
func _check_death_then_pause() -> void:
	await _start()
	main.player.take_damage(999999.0, main.player.global_position)
	await _wait(1.0)
	Game.set_paused(true)
	await _wait(5.0)
	_check("the post-death return waits while the board is open", Game.state == Game.GState.PLAYING)
	Game.set_paused(false)
	await _wait(4.5)
	_check("...then returns to the hangar", Game.state == Game.GState.MENU)
	_check("no stale pause board in the hangar",
		main._pause_lobby == null and get_tree().get_nodes_in_group("menu").size() == 1,
		"%d menu node(s)" % get_tree().get_nodes_in_group("menu").size())

	# A death timer from an abandoned mission must not end the next one.
	await _start()
	main.player.take_damage(999999.0, main.player.global_position)
	await _wait(0.5)
	main.to_menu()
	await _wait(0.3)
	await _start()
	await _wait(4.5)
	_check("an old death timer leaves the new mission alone", Game.state == Game.GState.PLAYING)


func _check_setup_restored() -> void:
	Game.time_of_day = 2
	await _start("city", "jeep")
	main.to_menu()
	await _wait(0.4)
	var m: MainMenu = main.menu
	_check("hangar offers the last battlefield, vehicle and time again",
		m.sel_level == "city" and MainMenu.VEHICLES[m.sel_vehicle][0] == "jeep" and m.sel_time == 2,
		"level=%s vehicle=%s time=%d" % [m.sel_level, MainMenu.VEHICLES[m.sel_vehicle][0], m.sel_time])
	var cf := ConfigFile.new()
	var saved: Dictionary = {}
	if cf.load("user://prefs.cfg") == OK:
		saved = cf.get_value("prefs", "last_setup", {})
	_check("last setup is saved to disk", saved.get("level") == "city", str(saved))


# Best scores belong to the battlefield they were earned on and survive restarts.
func _check_records() -> void:
	Game.records = {}
	await _start("town", "tank")
	Game.add_score(700)
	main.to_menu()
	await _wait(0.3)
	_check("leaving a mission records its score", Game.records.get("town", {}).get("score") == 700,
		str(Game.records))
	await _start("beach", "tank")
	_check("...and the next battlefield does not inherit it", not Game.records.has("beach"), str(Game.records))
	Game.add_score(300)
	main.player.take_damage(999999.0, main.player.global_position)
	await _wait(0.5)
	_check("dying records the score", Game.records.get("beach", {}).get("score") == 300, str(Game.records))
	main.to_menu()
	await _wait(0.3)
	main.menu.sel_level = "beach"
	main.menu._refresh_selection()
	_check("the menu shows the best for the picked battlefield",
		main.menu._record_label.text.begins_with("NEW BEST! 300"), main.menu._record_label.text)
	var cf := ConfigFile.new()
	cf.load("user://prefs.cfg")
	_check("records are saved to disk", cf.get_value("prefs", "records", {}).has("town"))

# Kill popups and streaks, the incoming-fire marker, and supply crates.
func _check_feedback() -> void:
	await _start("outdoor", "tank")
	var fx_node: HitFeedback = null
	for c in main.world.get_children():
		if c is HitFeedback:
			fx_node = c
	_check("a mission has hit feedback", fx_node != null)
	if fx_node == null:
		return
	var tank: PlayerTank = main.player
	var ahead: Vector3 = tank.global_position + Vector3(0, 0, -30)
	var before: int = Game.score
	Game.add_score(25, ahead)
	Game.add_score(25, ahead)
	_check("a quick second kill pays a streak bonus", Game.score - before == 50 + HitFeedback.STREAK_BONUS,
		"+%d" % (Game.score - before))
	var texts := fx_node._popups.filter(func(l): return l.visible).map(func(l): return l.text)
	_check("kills pop up where they happened", texts.any(func(t): return "DOUBLE KILL" in t), str(texts))
	var cam: Camera3D = main.rig.camera
	for side: float in [1.0, -1.0]:
		Game.report_hit(cam.global_position + cam.global_basis.x * 20.0 * side)
		var local: Vector3 = cam.to_local(fx_node._marker.global_position)
		_check("the fire marker points %s" % ("right" if side > 0 else "left"),
			fx_node._marker.visible and local.x * side > 0.1, str(local))
	Game.report_hit(cam.global_position + cam.global_basis.z * 20.0)
	_check("fire from behind shows at the bottom", cam.to_local(fx_node._marker.global_position).y < -0.1)
	Game.hp = 40.0
	fx_node.drop_crate(tank.global_position, SupplyCrate.Kind.REPAIR)
	await _wait(0.3)
	_check("driving onto a repair crate repairs", Game.hp >= 75.0, "hp=%.0f" % Game.hp)
	tank.ammo = 5
	tank.rockets_left = 1
	fx_node.drop_crate(tank.global_position, SupplyCrate.Kind.AMMO)
	await _wait(0.3)
	_check("an ammo crate restocks shells and rockets", tank.ammo == 17 and tank.rockets_left == 5,
		"ammo=%d rockets=%d" % [tank.ammo, tank.rockets_left])
	var far: SupplyCrate = fx_node.drop_crate(tank.global_position + Vector3(40, 0, 0), SupplyCrate.Kind.REPAIR)
	await _wait(0.3)
	_check("a distant crate waits", is_instance_valid(far))
	main.to_menu()
	await _wait(0.3)
	_check("crates and popups leave with the mission",
		get_tree().get_nodes_in_group("supply_crates").is_empty() and not is_instance_valid(fx_node))

# Starting a battlefield must not kill you: volcano once spawned the tank in lava.
func _check_spawns() -> void:
	for level: String in Levels.ORDER:
		main.to_menu()
		await _wait(0.2)
		await _start(level, "tank")
		await _wait(2.0)
		var p: Node3D = main.player
		if p == null:          # sphere world puts XR players on foot
			continue
		var floor_y: float = float(Levels.current.get("lava_y", -100.0)) + 1.0
		_check("spawning on %s is survivable" % level,
			Game.alive and Game.hp >= 100.0 and p.global_position.y > floor_y,
			"y=%.1f hp=%.0f" % [p.global_position.y, Game.hp])
		p.quick_start()
		await _wait(0.5)
		var from: Vector3 = p.global_position
		p.set_stick_drive(Vector2(0.0, 1.0))
		await _wait(2.5)
		var moved: float = Vector2(p.global_position.x - from.x, p.global_position.z - from.z).length()
		p.set_stick_drive(Vector2.ZERO)
		# the engine is still cranking for part of this; a wedged tank barely moves
		_check("can drive away from the %s spawn" % level, moved > 2.0, "%.1f m" % moved)


# The switch that stops the previous session's log being sent on its own.
func _check_log_switch() -> void:
	main.to_menu()
	await _wait(0.4)
	var m: MainMenu = main.menu
	var label := func() -> String:
		for b in m._buttons:
			if b.id == "autologs":
				return b.label.text
		return ""
	_check("logs are sent by default, and the menu says so", Game.auto_logs and label.call() == "AUTO-SEND LOGS: ON", label.call())
	m._press("autologs")
	var cf := ConfigFile.new()
	cf.load("user://prefs.cfg")
	_check("switching it off is shown and saved", not Game.auto_logs and label.call() == "AUTO-SEND LOGS: OFF"
		and cf.get_value("prefs", "auto_logs", true) == false, label.call())
	cf.load("user://prefs.cfg")
	var id: String = cf.get_value("prefs", "install_id", "")
	_check("logs are tagged with a random install id, not the hardware's", id == Game.install_id and id.length() == 16
		and id != OS.get_unique_id(), id)
	DirAccess.make_dir_recursive_absolute(MainMenu.LOGS_DIR)
	var write := func(file: String) -> void:
		var f := FileAccess.open(MainMenu.LOGS_DIR.path_join(file), FileAccess.WRITE)
		f.store_string("a previous session")
		f.close()
	write.call("godot2099-01-01.log")
	m._auto_http = null
	m._maybe_auto_upload_stale_log(true)
	_check("off: nothing is sent", m._auto_http == null)
	m._press("autologs")
	m._maybe_auto_upload_stale_log(true)
	_check("...and switching back on does not send the skipped one", m._auto_http == null)
	await _wait(1.2)   # file times have one-second steps
	write.call("godot2099-01-02.log")
	m._maybe_auto_upload_stale_log(true)
	_check("on: the next session's log is sent", m._auto_http != null)
	await _wait(0.5)

