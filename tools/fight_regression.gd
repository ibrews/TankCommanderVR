# Combat regressions, against the real main.tscn: who faces where, what can be hit,
# where shots land, what blocks a vehicle, how waves are built and rewarded.
# Run through tools/run_checks.py --only fight
extends Node3D

const K := Projectiles.Kind
var main: Node3D
var _failures := 0


func _check(label: String, ok: bool, detail := "") -> void:
	if not ok:
		_failures += 1
	print("[fight] %s: %s%s" % [label, "PASS" if ok else "FAIL", ("  (%s)" % detail) if detail else ""])


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _ready() -> void:
	main = load("res://scenes/main.tscn").instantiate()
	add_child(main)
	var deadline := Time.get_ticks_msec() + 20000
	while main.menu == null and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	await _check_hangar()
	_check_waves_on_paper()
	_check_dials()
	_check_replica_livery()
	await _check_facing()
	await _check_direct_hits()
	await _check_jeep_blocked()
	await _check_boat()
	await _check_aim_markers()
	await _check_tracers()
	await _check_hints()
	await _check_hands_off()
	await _check_abandoned_plane()
	await _check_crash_restart()
	await _check_wave_flow()
	await _check_boss()
	await _check_puffer()
	print("[fight] %d failure(s)" % _failures)
	get_tree().quit(1 if _failures else 0)


# A mission with no waves: the test puts its own enemies out.
func _start(level: String, vehicle: String) -> EnemyManager:
	if main.menu == null:
		main.to_menu()
		await _wait(0.3)
	Game.vehicle = vehicle
	main.menu.start_requested.emit(Game.Mode.SOLO, level, 1, "")
	await _wait(0.6)
	var em := get_tree().get_first_node_in_group("enemy_manager") as EnemyManager
	if em:       # sphere world has none
		em._running = false
	return em


func _open_ground(at: Vector3, lift := 0.1) -> Vector3:
	return Vector3(at.x, main.terrain.height(at.x, at.z) + lift, at.z)


# ---------------------------------------------------------------- hangar
# The turntable vehicle never runs its scripts, so a hint card that hides itself
# in _process would hang over it for good.
func _check_hangar() -> void:
	await _wait(1.0)
	var shown: Array[String] = []
	for v: String in ["jeep", "boat", "plane", "biplane", "heli"]:
		main._display_vehicle(v)
		await _wait(0.3)
		for card: Node3D in main._disp_root.find_children("*", "HintBoard", true, false):
			if card.is_visible_in_tree():
				shown.append(v)
	_check("the hangar's show vehicle has no hint card over it", shown.is_empty(), ", ".join(shown))


# ---------------------------------------------------------------- co-op copies
# A 0.8.0 host sends the turret angle as it is, wound past half a turn whenever the
# tank has tracked a target round its back. That is not a commander.
func _check_replica_livery() -> void:
	var pool := NetManager.ReplicaPool.new()
	add_child(pool)
	pool.apply([[0, 1, Transform3D(), 4.0], [0, 2, Transform3D(), -7.0], [0, 3, Transform3D(), NetManager.COMMANDER_TURN - 1.0],
		[0, 4, Transform3D(), NetManager.COMMANDER_TURN + 3.0]])
	var red: Array[int] = []
	for id: int in pool._nodes:
		if (pool._nodes[id].root.get_child(0) as MeshInstance3D).mesh == EnemyTank._cmd_hull:
			red.append(id)
	_check("only a marked commander is drawn red on the guest", red == [3, 4], str(red))
	pool.free()


# ---------------------------------------------------------------- waves
func _check_waves_on_paper() -> void:
	var rng := RandomNumberGenerator.new()
	var problems: Array[String] = []
	var seen := {}
	for dm: float in [0.3, 0.6, 1.08, 1.8, 2.7]:
		for s in 40:
			rng.seed = s
			var last := "mixed"
			for w in range(1, 26):
				var c := EnemyManager.compose(w, dm, last, rng)
				seen[c.theme] = true
				var total: int = c.commander + c.tanks + c.jeeps + c.squads * 3 + c.planes
				if total < 1 or total > 19:
					problems.append("wave %d x%.1f has %d units" % [w, dm, total])
				if (c.theme == "commander") != (w % EnemyManager.COMMANDER_EVERY == 0) or c.commander != int(c.theme == "commander"):
					problems.append("wave %d: commander out of turn" % w)
				if w >= 4 and c.theme == last:
					problems.append("wave %d repeats %s" % [w, last])
				if EnemyManager.describe(w, c, 1, 2).split("\n").size() != 2:
					problems.append("wave %d has a bad announcement" % w)
				last = c.theme
	_check("25 waves at 5 sizes stay within limits and never repeat a theme", problems.is_empty(), ", ".join(problems.slice(0, 4)))
	_check("every theme turns up", seen.size() == EnemyManager.TITLES.size(), str(seen.keys()))


# Every dial in tuning.cfg has to be read by something.
func _check_dials() -> void:
	var code := ""
	for f in DirAccess.get_files_at("res://scripts"):
		if f.ends_with(".gd") and f != "tune.gd":
			code += FileAccess.get_file_as_string("res://scripts/" + f)
	var dead: Array[String] = []
	for key: String in Tune.DEFAULTS:
		if not ("\"%s\"" % key) in code:
			dead.append(key)
	_check("every tuning.cfg dial does something", dead.is_empty(), ", ".join(dead))
	var off: Array[String] = []
	for kind in Projectiles.DIAL:
		if not is_equal_approx(Tune.DEFAULTS[Projectiles.DIAL[kind]], Projectiles.DIRECT[kind]):
			off.append(Projectiles.DIAL[kind])
	_check("default damage dials match the damage table", off.is_empty(), ", ".join(off))


# ---------------------------------------------------------------- facing
func _check_facing() -> void:
	await _start("outdoor", "tank")
	var tank: PlayerTank = main.current_vehicle
	var g := EnemyLight.Gunner.new(main.terrain, main.projectiles, tank)
	var c := EnemyPlane.new(main.terrain, main.projectiles, main.fx, tank)
	main.world.add_child(g)
	main.world.add_child(c)
	g.global_position = _open_ground(tank.global_position + Vector3(12, 0, -20))
	c.global_position = Vector3(0, 70, -250)
	c.start_transit(Vector2(0, 200))
	await _wait(0.5)
	var to_tank := (tank.global_position - g.global_position) * Vector3(1, 0, 1)
	_check("soldiers face you, rifle first", (-g.global_basis.z).dot(to_tank.normalized()) > 0.9)
	var a := c.global_position
	await _wait(0.5)
	_check("enemy planes fly nose first", (-c.global_basis.z).dot((c.global_position - a).normalized()) > 0.8)
	var draws := g.find_children("*", "MeshInstance3D", true, false).size()
	_check("a soldier is at most 3 meshes", draws <= 3, str(draws))


# ---------------------------------------------------------------- hits
func _check_direct_hits() -> void:
	for v: String in ["tank", "jeep", "boat", "plane", "biplane", "heli"]:
		await _start("beach" if v == "boat" else "outdoor", v)
		var p: Node3D = main.current_vehicle
		p.set_physics_process(false)
		Game.hp = 100.0
		var at: Vector3 = p.global_position + Vector3(0, 0.9 if v in ["tank", "jeep", "boat"] else 0.0, 0)
		main.projectiles.fire(K.ENEMY_MG, at + p.global_basis.x * 15.0, -p.global_basis.x * 200.0)
		await _wait(0.4)
		_check("a bullet hurts the %s" % v, Game.hp < 100.0, "hp=%.1f" % Game.hp)
	_check("enemy fire can hit the player on foot", (Projectiles.ENEMY_HITS & OnFootBody.LAYER) != 0)


# ---------------------------------------------------------------- driving
func _check_jeep_blocked() -> void:
	await _start("outdoor", "jeep")
	var jeep: PlayerJeep = main.current_vehicle
	var fwd := -jeep.global_basis.z
	var wall_at := jeep.global_position + fwd * 14.0
	MeshKit.add_static_box_collider(main.world, wall_at + Vector3(0, 3, 0), Vector3(30, 14, 2), jeep.rotation.y)
	await get_tree().physics_frame
	jeep.set_stick_drive(Vector2(0, 1))
	await _wait(4.0)
	var past := (jeep.global_position - wall_at).dot(fwd)
	_check("a wall stops the jeep", past < 0.0 and past > -8.0, "%.1f m from it" % past)
	jeep.set_stick_drive(Vector2.ZERO)

	await _start("outdoor", "jeep")
	jeep = main.current_vehicle
	fwd = -jeep.global_basis.z
	var g := EnemyLight.Gunner.new(main.terrain, main.projectiles, jeep)
	main.world.add_child(g)
	g.set_physics_process(false)
	g.global_position = _open_ground(jeep.global_position + fwd * 16.0)
	jeep.set_stick_drive(Vector2(0, 1))
	await _wait(3.0)
	_check("a moving jeep runs a soldier over", not is_instance_valid(g) or g._dead)
	_check("...and keeps going", jeep.spd > 5.0, "%.1f m/s" % jeep.spd)
	jeep.set_stick_drive(Vector2.ZERO)

	await _start("beach", "jeep")
	jeep = main.current_vehicle
	var deep := _find_water()
	var dir := (deep - jeep.global_position) * Vector3(1, 0, 1)
	jeep.yaw = atan2(-dir.x, -dir.z)
	jeep.global_position = _shore(jeep.global_position, deep)
	jeep.set_stick_drive(Vector2(0, 1))
	var lowest := 0.0
	for i in 40:
		await _wait(0.1)
		lowest = minf(lowest, main.terrain.height(jeep.global_position.x, jeep.global_position.z))
	jeep.set_stick_drive(Vector2.ZERO)
	_check("deep water stops the jeep", lowest > -2.0, "ground under it %.1f m" % lowest)


func _find_water() -> Vector3:
	for r in range(20, 240, 10):
		for i in 24:
			var p := Vector2.from_angle(TAU * i / 24.0) * r
			if main.terrain.height(p.x, p.y) < -3.0:
				return Vector3(p.x, 0, p.y)
	return Vector3.INF


# last dry point on the way to the water
func _shore(from: Vector3, to: Vector3) -> Vector3:
	var last := from
	for i in 200:
		var p := from.lerp(to, i / 200.0)
		if main.terrain.height(p.x, p.z) < 0.3:
			break
		last = p
	return _open_ground(last)


func _check_boat() -> void:
	await _start("beach", "boat")
	var boat: PlayerBoat = main.current_vehicle
	var fwd := -boat.global_basis.z
	var from := boat.global_position
	boat.set_stick_drive(Vector2(0, -1))
	await _wait(3.0)
	boat.set_stick_drive(Vector2.ZERO)
	_check("the boat can back up", (boat.global_position - from).dot(fwd) < -1.0,
		"%.1f m" % (boat.global_position - from).dot(fwd))
	var shots: int = main.projectiles.player_shots
	for i in 10:
		boat.fire_primary()
	_check("the deck gun reloads between shots", main.projectiles.player_shots - shots == 1,
		"%d shots" % (main.projectiles.player_shots - shots))


# ---------------------------------------------------------------- aiming
func _check_aim_markers() -> void:
	await _start("outdoor", "jeep")
	var jeep: PlayerJeep = main.current_vehicle
	await _wait(0.3)
	var marks := jeep.find_children("*", "AimMarker", false, false)
	_check("the jeep shows where its cannon will land", marks.size() == 1 and marks[0].visible)
	await _compare_impact(marks[0], func(): jeep.fire_primary(), "cannon", 3.0)
	await _start("outdoor", "plane")
	var plane: PlayerPlane = main.current_vehicle
	await _wait(0.5)
	for m: AimMarker in plane.find_children("*", "AimMarker", false, false):
		if m.kind == K.BOMB:
			await _compare_impact(m, func(): plane.drop_bomb(), "bomb", 8.0)


func _compare_impact(m: AimMarker, shoot: Callable, what: String, tolerance: float) -> void:
	var expect := m.predict()
	shoot.call()
	if main.projectiles._active.is_empty() or not expect.is_finite():
		_check("the %s marker has a target" % what, false)
		return
	var round_: Dictionary = main.projectiles._active.back()
	var limit := Time.get_ticks_msec() + 12000
	while round_ in main.projectiles._active and Time.get_ticks_msec() < limit:
		await get_tree().physics_frame
	var off: float = (round_.pos as Vector3).distance_to(expect)
	# round_.pos is one tick short of the impact
	_check("the %s lands on its marker" % what, off < tolerance, "%.1f m off" % off)


func _check_tracers() -> void:
	await _start("outdoor", "tank")
	var hits := [0]
	main.projectiles.enemy_hit.connect(func(_at, _k): hits[0] += 1)
	for i in 14:
		main.projectiles.fire(K.ENEMY_SHELL, Vector3(i * 3.0, 90, 0), Vector3(0, 30, 0))
	var meshes := {}
	for r in main.projectiles._active:
		meshes[r.mesh] = true
	_check("14 shells in the air have 14 tracers", meshes.size() == main.projectiles._active.size(),
		"%d for %d" % [meshes.size(), main.projectiles._active.size()])
	var e := EnemyTank.new(main.terrain, main.projectiles, main.fx, main.current_vehicle)
	main.world.add_child(e)
	e.set_physics_process(false)
	e.global_position = _open_ground(main.current_vehicle.global_position + Vector3(25, 0, -25))
	await get_tree().physics_frame
	await get_tree().physics_frame
	main.projectiles.fire(K.SHELL, e.global_position + Vector3(0, 1, 12), Vector3(0, 0, -150), [], true)
	await _wait(0.4)
	_check("a hit that does not kill is confirmed", hits[0] == 1 and e.hp < 55.0, "%d, hp=%.0f" % [hits[0], e.hp])


# ---------------------------------------------------------------- hint card
func _check_hints() -> void:
	for v: String in ["jeep", "boat", "plane", "biplane", "heli"]:
		await _start("beach" if v == "boat" else "outdoor", v)
		var cards: Array = main.current_vehicle.find_children("*", "HintBoard", true, false)
		_check("the %s has a hint card" % v, cards.size() == 1 and cards[0].visible)
		if cards.is_empty():
			continue
		var card: HintBoard = cards[0]
		var eye: Vector3 = main.current_vehicle.cockpit["seat_anchor"].to_global(main.current_vehicle.cockpit["eye_local"])
		var up := rad_to_deg((card.global_position - eye).angle_to(-main.current_vehicle.global_basis.z))
		_check("...above the windscreen, not behind it", up > 15.0 and up < 30.0, "%.0f deg up" % up)
		card._age = 9.0
		card._moved = 100.0
		main.projectiles.player_shots += 1
		await _wait(HintBoard.FADE + 0.4)
		_check("...and leaves once you have driven and fired", not is_instance_valid(card))


# Read the hint card for 40 seconds without touching the stick, on every battlefield.
func _check_hands_off() -> void:
	var crashed: Array[String] = []
	for v: String in ["plane", "biplane"]:
		for level: String in Levels.ORDER:
			await _start(level, v)
			var p: Node3D = main.current_vehicle
			if not p is PlayerPlane:
				continue
			p.set_physics_process(false)
			for i in 72 * 40:
				p._physics_process(1.0 / 72.0)
				if p._crashed:
					crashed.append("%s on %s after %.0f s" % [v, level, i / 72.0])
					break
	_check("a plane left alone does not fly into the ground", crashed.is_empty(), ", ".join(crashed))


# The pilot has bailed out: the plane flies on and comes down, as it always did. The
# hands-off climb is for a pilot reading the card, not for an empty cockpit.
func _check_abandoned_plane() -> void:
	for v: String in ["plane", "biplane"]:
		await _start("outdoor", v)
		var p: PlayerPlane = main.current_vehicle
		p.set_physics_process(false)
		p.release_controls()
		main.current_vehicle = null
		var down := -1.0
		for i in 72 * 60:
			p._physics_process(1.0 / 72.0)
			if p._crashed:
				down = i / 72.0
				break
		_check("an abandoned %s comes down" % v, down >= 0.0, "%.0f s" % down if down >= 0.0 else "still flying after 60 s")


# ---------------------------------------------------------------- crash
func _check_crash_restart() -> void:
	for v: String in ["plane", "heli"]:
		await _start("outdoor", v)
		var p: Node3D = main.current_vehicle
		p._crash()
		await _wait(0.3)
		Game.restart()
		await _wait(0.3)
		var life: int = p._life
		await _wait(3.2)
		_check("restarting after a %s crash respawns once" % v, p._life == life, "%d extra" % (p._life - life))


# ---------------------------------------------------------------- a real wave
func _check_wave_flow() -> void:
	var em := await _start("outdoor", "tank")
	var feedback: HitFeedback = main.world.find_children("*", "HitFeedback", false, false)[0]
	Game.hp = 100.0
	em.wave = EnemyManager.COMMANDER_EVERY - 1
	em._between = 0.1
	em._running = true
	await _wait(0.4)
	_check("a wave is announced", "ENEMY COMMANDER" in main.hud.notice_text(), main.hud.notice_text().replace("\n", " / "))
	var boss: EnemyTank = null
	for n in em._living:
		if n is EnemyTank and n.commander:
			boss = n
	_check("the commander is on the field", boss != null and boss.hp > 100.0)
	if boss == null:
		return
	_check("nobody is pointed out early in a wave", em.stragglers().is_empty())
	var others := em._living.duplicate()
	others.erase(boss)
	for n in others:
		n.take_damage(99999.0, n.global_position)
	em._wave_t = EnemyManager.STRAGGLER_AFTER
	await _wait(0.2)
	_check("the last enemy gets pointed out", em.stragglers() == [boss] and feedback._tags[0].visible
		and "COMMANDER" in feedback._tags[0].text, feedback._tags[0].text)
	for c in get_tree().get_nodes_in_group("supply_crates"):
		c.queue_free()
	await get_tree().process_frame
	em._untouched = true
	var before := Game.score
	var crates := get_tree().get_nodes_in_group("supply_crates").size()
	boss.take_damage(99999.0, boss.global_position)
	_check("the commander always leaves a crate", get_tree().get_nodes_in_group("supply_crates").size() == crates + 1)
	var after_kill := Game.score
	await _wait(0.2)
	_check("clearing a wave untouched pays both bonuses",
		Game.score - after_kill == EnemyManager.WAVE_BONUS + EnemyManager.UNTOUCHED_BONUS, "+%d" % (Game.score - after_kill))
	_check("...and says so", "NOT A SCRATCH" in main.hud.notice_text(), main.hud.notice_text().replace("\n", " / "))
	_check("...once", after_kill > before)
	await _wait(0.5)
	_check("...without paying again", Game.score - after_kill == EnemyManager.WAVE_BONUS + EnemyManager.UNTOUCHED_BONUS)
	_check("the pointer goes away", not feedback._tags[0].visible and not feedback._arrows[0].visible)


# ---------------------------------------------------------------- the villain
func _check_boss() -> void:
	var em := await _start("babyroom", "tank")
	em._running = false
	var boss := get_tree().get_first_node_in_group("level_boss") as Npc.GiantBaby
	_check("the baby room has its boss", boss != null and boss.is_in_group("enemies"))
	if boss == null:
		return
	var tank: Node3D = main.player
	var place := func(distance: float, yaw: float) -> void:
		boss.global_position = tank.global_position + Vector3(0, 0, -distance)
		boss.rotation.y = yaw          # PI faces the tank (+Z), 0 faces away
		boss._gloat = 0.0
		boss._step_t = 0.0
		boss._contact_cd = 0.0
	var gap := func() -> float:
		return Vector2(boss.global_position.x - tank.global_position.x,
			boss.global_position.z - tank.global_position.z).length()
	place.call(40.0, PI)
	boss._wake = 3.0
	await _wait(1.0)
	_check("it glares for a moment before coming", absf(gap.call() - 40.0) < 0.5, "%.1f m" % gap.call())
	boss._wake = 0.0
	await _wait(2.0)
	_check("then it comes for you", gap.call() < 36.0, "40 m -> %.1f m" % gap.call())
	place.call(40.0, 0.0)
	await _wait(0.5)
	var turned := absf(angle_difference(0.0, boss.rotation.y))
	_check("it turns slowly enough to dodge", turned > 0.2 and turned < 1.0, "%.2f rad in 0.5 s" % turned)
	Game.hp = 100.0
	place.call(10.0, PI)
	await _wait(0.4)
	_check("a stomp hurts and it stops to laugh", Game.hp < 100.0 and boss._gloat > 0.0, "hp=%.0f" % Game.hp)
	var hp_then := Game.hp
	var at := boss.global_position
	await _wait(1.2)
	_check("laughing, it neither moves nor hurts you", boss.global_position.distance_to(at) < 0.2 and Game.hp >= hp_then,
		"hp %.0f -> %.0f" % [hp_then, Game.hp])
	place.call(150.0, PI)
	boss.global_position.x = 500.0
	await _wait(0.2)
	_check("it stays inside the room", Vector2(boss.global_position.x, boss.global_position.z).length() <= main.terrain.arena_radius,
		str(boss.global_position))
	place.call(60.0, PI)
	var score := Game.score
	boss.take_damage(99999.0, boss.global_position)
	await _wait(1.3)
	_check("it can be beaten", boss._dead and not boss.is_in_group("enemies") and Game.score >= score + 300
		and absf(boss.rotation.x - PI / 2.0) < 0.05)
	Game.restart()
	await _wait(0.3)
	_check("a restart stands it back up", not boss._dead and boss.is_in_group("enemies") and boss.hp == Tune.v("baby_hp")
		and absf(boss.rotation.x) < 0.01 and boss._wake > 0.0)


func _check_puffer() -> void:
	await _start("outdoor", "tank")
	var tank: Node3D = main.player
	var p := Npc.Puffer.new()
	p.terrain = main.terrain
	p.player = tank
	main.world.add_child(p)
	p.global_position = _open_ground(tank.global_position + Vector3(0, 0, -20))
	var from := p.global_position.distance_to(tank.global_position)
	await _wait(1.0)
	_check("the green critter waddles at you", p.global_position.distance_to(tank.global_position) < from - 1.5)
	p.global_position = _open_ground(tank.global_position + Vector3(0, 0, -5))
	await _wait(0.6)
	_check("...swells before it pops", is_instance_valid(p) and p._body.scale.x > 1.1)
	await _wait(1.6)
	_check("...and pops", not is_instance_valid(p))

