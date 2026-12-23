# Wave spawner v2: escalating mixed waves (tanks, jeeps, gunner squads,
# mortars, planes), difficulty scaling, music threat reporting, VO callouts.
class_name EnemyManager
extends Node3D

var terrain: Terrain
var projectiles: Projectiles
var fx: FxPool
var player: CharacterBody3D   # PlayerTank or PlayerPlane

const WAVE_BONUS := 250
const UNTOUCHED_BONUS := 200
const COMMANDER_EVERY := 5
const STRAGGLER_AFTER := 25.0   # seconds into a wave before the last enemies get pointed out
const TITLES := {"mixed": "", "armor": "ARMOR COLUMN", "jeeps": "JEEP RUSH", "air": "AIR RAID",
	"infantry": "INFANTRY ATTACK", "commander": "ENEMY COMMANDER"}

var wave := 0
var theme := "mixed"
var _fighting := false          # a wave is on the field and not yet cleared
var _untouched := true
var _wave_t := 0.0
var _living: Array[Node3D] = []
var _waves_here := 0   # waves spawned on THIS battlefield; endless moves on after 3
var _between := 4.0
var _running := true

func _init(t: Terrain, p: Projectiles, f: FxPool, pl: CharacterBody3D) -> void:
	terrain = t
	projectiles = p
	fx = f
	player = pl
	name = "EnemyManager"

func _ready() -> void:
	add_to_group("enemy_manager")   # host god-mode "add bots" targets this
	Game.game_over.connect(func(): _running = false)
	Game.game_restarted.connect(_on_restart)
	Game.player_hit.connect(func(_from): _untouched = false)
	if Game.mode == Game.Mode.VERSUS:
		_running = false  # pure duel: no AI waves
	if Game.wave > 0:
		# arrived here mid-endless-tour: resume escalation, allow a breather
		wave = Game.wave
		_between = 12.0

func _on_restart() -> void:
	for n in get_tree().get_nodes_in_group("enemies") + get_tree().get_nodes_in_group("planes"):
		if n is Npc.GiantBaby:
			continue   # the level's boss, not part of a wave: it resets itself
		n.queue_free()
	for c in get_children():
		c.queue_free()
	wave = 0
	theme = "mixed"
	_fighting = false
	_living.clear()
	_waves_here = 0
	_between = 5.0
	_running = Game.mode != Game.Mode.VERSUS

func _process(delta: float) -> void:
	_living.clear()
	if not _running:
		Sfx.set_threat(0.0)
		return
	var alive := 0
	var near := 0
	for c in get_children():
		if not is_instance_valid(c) or c.is_queued_for_deletion():
			continue
		var ok := true
		if c is EnemyTank and c.state == EnemyTank.State.DEAD:
			ok = false
		elif c is EnemyPlane and c.state == EnemyPlane.State.SPIRAL:
			ok = false
		elif c.get("_dead") == true:
			ok = false
		if ok:
			alive += 1
			if c is Node3D:
				_living.append(c)
			if c is Node3D and c.global_position.distance_to(player.global_position) < 140.0:
				near += 1
	Sfx.set_threat(clampf(near / 2.0, 0.0, 1.0))
	_wave_t += delta
	if alive == 0:
		if _fighting:
			_wave_cleared()
		_between -= delta
		if _between <= 0.0:
			_spawn_wave()
	elif wave > 0:
		_between = 8.0

# The last one or two enemies of a wave that has dragged on, so nobody has to hunt
# the map for a single soldier. Empty otherwise.
func stragglers() -> Array[Node3D]:
	if not _fighting or _wave_t < STRAGGLER_AFTER or _living.size() > 2:
		return []
	return _living.filter(func(n): return is_instance_valid(n) and not n.is_queued_for_deletion())

func _wave_cleared() -> void:
	_fighting = false
	if not Game.alive:
		return
	Game.add_score(WAVE_BONUS)
	var text := "WAVE %d CLEARED  +%d" % [wave, WAVE_BONUS]
	if _untouched:
		Game.add_score(UNTOUCHED_BONUS)
		text += "\nNOT A SCRATCH  +%d" % UNTOUCHED_BONUS
	_announce(text)
	Sfx.sting("sting_wave")
	Sfx.vo("vo_wave_clear", 2, 15.0)

func _announce(text: String) -> void:
	var m := get_tree().get_first_node_in_group("main")
	if m and m.get("hud") and Game.ui_visible:
		m.hud.notify(text)

# What wave `w` is made of. Pure, so the checks can sweep it: `dm` is the size
# multiplier, `last` the previous theme (never repeated back to back).
static func compose(w: int, dm: float, last: String, rng: RandomNumberGenerator) -> Dictionary:
	var kind := "mixed"
	if w % COMMANDER_EVERY == 0:
		kind = "commander"
	elif w >= 3:
		var pool := ["mixed", "armor", "jeeps", "air", "infantry"].filter(func(t): return t != last)
		kind = pool[rng.randi() % pool.size()]
	var c := {"theme": kind, "commander": 0, "tanks": 0, "jeeps": 0, "squads": 0, "planes": 0}
	match kind:
		"armor":
			c.tanks = clampi(int((2 + w * 0.7) * dm), 2, 6)
		"jeeps":
			c.jeeps = clampi(int((2 + w * 0.6) * dm), 3, 6)
			c.tanks = 1
		"air":
			c.planes = clampi(int((1 + w * 0.4) * dm), 2, 3)
			c.tanks = 1
		"infantry":
			c.squads = clampi(int((1 + w * 0.4) * dm), 2, 3)
			c.jeeps = 1
		_:
			c.tanks = maxi(mini(int((1 + w * 0.8) * dm), 6), 1)
			c.jeeps = mini(int((w - 1) * 0.8 * dm) + (1 if w >= 2 else 0), 4)
			c.squads = 0 if w < 2 else (1 if w < 4 else 2)
			c.planes = 0 if w < 2 else (1 if w < 4 else clampi(int(2 * dm), 1, 3))
			if kind == "commander":
				c.commander = 1
				# a boss and its escort, not a full wave plus a boss
				c.tanks = maxi(c.tanks - 2, 1)
				c.jeeps = mini(c.jeeps, 2)
				c.squads = 1
				c.planes = 1
	return c

static func describe(w: int, c: Dictionary, mortars: int, ships: int) -> String:
	var parts: Array[String] = []
	for e in [["commander", "commander"], ["tanks", "tank"], ["jeeps", "jeep"], ["squads", "squad"], ["planes", "plane"]]:
		if c[e[0]] > 0:
			parts.append("%d %s%s" % [c[e[0]], e[1], "s" if c[e[0]] > 1 else ""])
	if mortars > 0:
		parts.append("%d mortar%s" % [mortars, "s" if mortars > 1 else ""])
	if ships > 0:
		parts.append("%d warship%s" % [ships, "s" if ships > 1 else ""])
	var title: String = TITLES[c.theme]
	return "WAVE %d%s\n%s" % [w, "" if title == "" else "  " + title, ", ".join(parts)]

# Host god-mode: drop `count` extra enemy tanks into the live fight right now,
# same construction/placement as a wave spawn (just tanks — the simplest,
# most legible "more enemies" knob). Re-arms the spawner if the arena had
# been cleared so the fresh bots aren't the only thing left with no follow-up.
func spawn_bots(count: int) -> void:
	for i in maxi(count, 1):
		var e := EnemyTank.new(terrain, projectiles, fx, player)
		e.hp = Tune.v("enemy_tank_hp")
		add_child(e)
		e.global_position = _ring_pos(120.0, 180.0)
	_running = Game.mode != Game.Mode.VERSUS

func _ring_pos(r_min: float, r_max: float, want_water := false) -> Vector3:
	var ring: Array = Levels.current.get("spawn_ring", [])
	if ring.size() == 2 and not want_water:
		r_min = ring[0]
		r_max = ring[1]
	var wet_level: bool = Levels.current.get("coast", false) \
		or Levels.current.get("island", false) or Levels.current.get("archipelago", false)
	var pos := Vector3.ZERO
	for i in 40:
		var a := Game.rng.randf() * TAU
		var r := Game.rng.randf_range(r_min, r_max)
		pos = Vector3(cos(a) * r, 0, sin(a) * r)
		var h := terrain.height(pos.x, pos.z)
		if want_water:
			if h < -1.8:
				break
		elif h > 0.2 or not wet_level:
			break   # ground units never spawn in the drink
	pos.y = terrain.height(pos.x, pos.z) + 0.1
	if want_water:
		pos.y = -0.8
	return pos

func _spawn_wave() -> void:
	# Counted per battlefield: the wave number travels with the player, so
	# `wave % 3` fired again on arrival and hopped maps forever.
	if Game.endless and _waves_here >= 3:
		# 3 waves cleared on this battlefield — tour moves somewhere new
		_running = false
		Game.add_score(400)
		Sfx.sting("sting_wave")
		var m: Node = get_tree().get_first_node_in_group("main")
		if m:
			m.call_deferred("endless_travel")
			return
		_running = true   # no main found (harness edge) — keep fighting here
	wave += 1
	_waves_here += 1
	Game.set_wave(wave)
	if wave == 1:
		Sfx.vo("vo_wave", 2, 4.0)
	if wave == 3:
		Sfx.vo("vo_wave2", 1, 20.0)

	if Levels.current.get("gym", false):
		Sfx.play_ui("whistle", -4.0)
		Sfx.vo("vo_gym_wave", 2, 25.0)
	var dm := Game.diff(0.6, 1.0, 1.5) * Tune.v("wave_size_scale")
	var mix := compose(wave, dm, theme, Game.rng)
	theme = mix.theme
	_fighting = true
	_untouched = true
	_wave_t = 0.0
	var mortars: Array = Levels.current.get("mortars", []) if wave >= 2 else []

	# Spawn rings brought in close to half their old radius (Alex, live
	# headset: "why do they never spawn close to me" -- 150-200m put tanks
	# at or beyond detect_range_day's 150m base, on top of the wave-size
	# fix from earlier tonight, so first contact could take a long time
	# even once enemies existed at all).
	for i in mix.tanks + mix.commander:
		var e := EnemyTank.new(terrain, projectiles, fx, player)
		e.commander = i < mix.commander
		e.hp = Tune.v("enemy_tank_hp") * (3.0 if e.commander else 1.0)
		e.accuracy = maxf(0.10 - wave * 0.012, 0.03) / (Game.diff(0.75, 1.0, 1.4) * Tune.v("enemy_accuracy_scale"))
		e.cadence = maxf(6.5 - wave * 0.4, 3.5) * Tune.v("enemy_cadence_scale") / Game.diff(0.8, 1.0, 1.3)
		add_child(e)
		e.global_position = _ring_pos(70.0, 110.0)
	for i in mix.jeeps:
		var j := EnemyLight.Jeep.new(terrain, projectiles, fx, player)
		add_child(j)
		j.global_position = _ring_pos(55.0, 90.0)
	for s in mix.squads:
		var center := _ring_pos(40.0, 70.0)
		for k in 3:
			var g := EnemyLight.Gunner.new(terrain, projectiles, player)
			add_child(g)
			var off := Vector3(Game.rng.randf_range(-6, 6), 0, Game.rng.randf_range(-6, 6))
			g.global_position = center + off
			g.global_position.y = terrain.height(g.global_position.x, g.global_position.z) + 0.05
	for mp in mortars:
		var m := EnemyLight.Mortar.new(terrain, projectiles, fx, player)
		add_child(m)
		m.global_position = Vector3(mp.x, terrain.height(mp.x, mp.y) + 0.1, mp.y)
	for i in mix.planes:
		var p := EnemyPlane.new(terrain, projectiles, fx, player)
		add_child(p)
		# Player spawn sits near one edge of the map (Terrain.SPAWN_CENTER /
		# terrain.spawn), not the arena center -- a plane that just orbits
		# near its own random spawn point never gives a real flyover (Alex,
		# live playtest: "spawn on one side going into the direction of the
		# farthest side of the map, we spawn near the edge"). So: spawn the
		# plane on a random point on the outer ring, then aim it at that
		# point reflected through the player's spawn -- the flight line
		# passes over the player's spawn area and lands on the far side of
		# the arena, i.e. the longest possible flythrough for that spawn
		# point. It drops out of TRANSIT into its normal orbit once it
		# arrives or gets close enough to the player to engage (enemy_plane.gd).
		var plane_ring := maxf(terrain.arena_radius * 1.3, 300.0)
		var a := Game.rng.randf() * TAU
		var spawn_xz := Vector2(cos(a), sin(a)) * plane_ring
		p.global_position = Vector3(spawn_xz.x, 70.0, spawn_xz.y)
		var far_target := terrain.spawn * 2.0 - spawn_xz
		p.start_transit(far_target)
	# warships raid coastal levels from the deep water
	var ships_base: int = Levels.current.get("ships", 0)
	var ship_count := 0
	if ships_base > 0:
		Sfx.vo("vo_ship", 2, 45.0)
		var ships := mini(int(ships_base * dm) + int((wave - 1) / 2.0), 4)
		ship_count = maxi(ships, 1)
		for i in ship_count:
			var sh := EnemyShip.new(terrain, projectiles, fx, player)
			sh.hp = Tune.v("enemy_ship_hp")
			sh.accuracy = maxf(0.10 - wave * 0.01, 0.04) / (Game.diff(0.75, 1.0, 1.4) * Tune.v("enemy_accuracy_scale"))
			sh.cadence = maxf(7.0 - wave * 0.3, 4.0) * Tune.v("enemy_cadence_scale") / Game.diff(0.8, 1.0, 1.3)
			add_child(sh)
			sh.global_position = _ring_pos(110.0, 185.0, true)
	_announce(describe(wave, mix, mortars.size(), ship_count))
	_between = 8.0
