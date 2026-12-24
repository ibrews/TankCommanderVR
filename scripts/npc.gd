# Non-combat characters: the cabbage merchant (every level, indestructible,
# extremely destructible stand), a suspicious green hissing critter, and the
# villainous giant baby who owns the baby-room level.
class_name Npc
extends Object


# ============================================================ Cabbage merchant
class CabbageMan:
	extends Node3D

	var stand: StaticBody3D
	var arms_l: Node3D
	var arms_r: Node3D
	var destroyed := false
	var _greeted := false
	var player: Node3D

	static func spawn(parent: Node3D, terrain: Terrain, pl: Node3D) -> CabbageMan:
		var c := CabbageMan.new()
		c.player = pl
		var s := terrain.spawn
		var rng := Game.rng
		for attempt in 12:
			var a := rng.randf() * TAU
			var p := Vector2(s.x + cos(a) * 34.0, s.y + sin(a) * 34.0)
			if p.length() < terrain.arena_radius - 10.0:
				c.position = Vector3(p.x, terrain.height(p.x, p.y), p.y)
				break
		parent.add_child(c)
		return c

	func _ready() -> void:
		# the stand (this is the part kids will absolutely destroy)
		stand = StaticBody3D.new()
		stand.collision_layer = 1
		stand.set_script(null)
		add_child(stand)
		var st := MeshKit.begin()
		var wood := Color(0.5, 0.36, 0.2)
		MeshKit.box(st, Transform3D(Basis(), Vector3(0, 0.75, 0)), Vector3(2.2, 0.1, 1.1), wood)
		for sx in [-1.0, 1.0]:
			MeshKit.box(st, Transform3D(Basis(), Vector3(sx, 0.38, 0)), Vector3(0.12, 0.76, 1.0), wood * 0.85)
		MeshKit.box(st, Transform3D(Basis(Vector3.RIGHT, deg_to_rad(-14)), Vector3(0, 1.9, -0.2)), Vector3(2.4, 0.06, 1.4), Color(0.75, 0.3, 0.25))
		for px in [-1.15, 1.15]:
			MeshKit.cyl(st, Transform3D(Basis(), Vector3(px, 1.3, -0.5)), 0.05, 0.05, 1.4, 6, wood * 0.9)
		var mesh := MeshInstance3D.new()
		mesh.mesh = MeshKit.commit(st, MeshKit.mat_vcol())
		stand.add_child(mesh)
		var cabbages := MeshKit.begin()
		var rng := Game.rng
		for i in 12:
			var green := Color(0.45, 0.68, 0.3).lerp(Color(0.6, 0.8, 0.45), rng.randf())
			MeshKit.cyl(cabbages, Transform3D(Basis(),
				Vector3(rng.randf_range(-0.9, 0.9), 0.94 + (0.18 if i > 7 else 0.0), rng.randf_range(-0.35, 0.35))),
				0.16, 0.13, 0.24, 7, green)
		var cm := MeshInstance3D.new()
		cm.mesh = MeshKit.commit(cabbages, MeshKit.mat_vcol(0.7))
		cm.name = "Cabbages"
		stand.add_child(cm)
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = Vector3(2.3, 2.0, 1.2)
		shape.shape = box
		shape.position = Vector3(0, 1.0, 0)
		stand.add_child(shape)
		# route damage from the stand body to us
		stand.set_meta("cabbage_owner", self)
		# the merchant himself (unkillable: no collider at all)
		var mst := MeshKit.begin()
		MeshKit.cyl(mst, Transform3D(Basis(), Vector3(0, 0.75, 0)), 0.3, 0.36, 1.5, 8, Color(0.45, 0.32, 0.2))
		MeshKit.cyl(mst, Transform3D(Basis(), Vector3(0, 1.68, 0)), 0.16, 0.14, 0.3, 8, Color(0.8, 0.62, 0.45))
		MeshKit.cyl(mst, Transform3D(Basis(), Vector3(0, 1.9, 0)), 0.34, 0.05, 0.16, 8, Color(0.75, 0.65, 0.35))
		var body := MeshInstance3D.new()
		body.mesh = MeshKit.commit(mst, MeshKit.mat_vcol())
		body.position = Vector3(0, 0, 0.9)
		add_child(body)
		arms_l = _arm(body, -1)
		arms_r = _arm(body, 1)
		set_meta("is_cabbage_man", true)

	func _arm(body: Node3D, side: int) -> Node3D:
		var pivot := Node3D.new()
		pivot.position = Vector3(side * 0.32, 1.45, 0)
		body.add_child(pivot)
		var st := MeshKit.begin()
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, -0.3, 0)), 0.06, 0.05, 0.6, 6, Color(0.45, 0.32, 0.2))
		var m := MeshInstance3D.new()
		m.mesh = MeshKit.commit(st, MeshKit.mat_vcol())
		pivot.add_child(m)
		pivot.rotation.z = side * 0.25
		return pivot

	func _process(_delta: float) -> void:
		if not _greeted and player and global_position.distance_to(player.global_position) < 16.0:
			_greeted = true
			Sfx.play_at("char_cabbage_hello", global_position + Vector3(0, 1.7, 0.9), 4.0, 1.0, 40.0)

	func tragedy() -> void:
		if destroyed:
			return
		destroyed = true
		var cb := stand.get_node_or_null("Cabbages")
		if cb:
			cb.queue_free()
		var fx: FxPool = get_tree().get_first_node_in_group("fx")
		if fx:
			fx.debris_burst(stand.global_position + Vector3(0, 1.2, 0), 12, Color(0.5, 0.75, 0.35))
			fx.dust(stand.global_position + Vector3(0, 0.8, 0), 1.4)
		Sfx.play_at("debris", stand.global_position, 0.0)
		Sfx.play_at("char_cabbage_%d" % (1 + Game.rng.randi() % 3),
			global_position + Vector3(0, 1.7, 0.9), 6.0, 1.0, 120.0)
		# arms up + anguished hops
		var tw := create_tween()
		tw.set_parallel(true)
		tw.tween_property(arms_l, "rotation:z", -2.6, 0.25)
		tw.tween_property(arms_r, "rotation:z", 2.6, 0.25)
		var hop := create_tween()
		hop.set_loops(6)
		hop.tween_property(self, "position:y", position.y + 0.35, 0.18)
		hop.tween_property(self, "position:y", position.y, 0.18)
		get_tree().create_timer(2.2).timeout.connect(func(): Sfx.vo("vo_cabbage", 1, 120.0))
		Game.add_score(-50, global_position)  # shame.


# ============================================================ Green critter
# A lumpy, spiky puffball with mismatched eyes on stalks. Waddles at you,
# swells up, flashes and pops. (It used to be a plain green block figure that
# read as another game's monster; keep it an original shape.)
class Puffer:
	extends CharacterBody3D

	var terrain: Terrain
	var player: Node3D
	var _fuse := -1.0
	var _mat: StandardMaterial3D
	var _body: MeshInstance3D
	var _waddle := 0.0

	static func maybe_spawn(parent: Node3D, t: Terrain, pl: Node3D) -> void:
		if Game.rng.randf() > 0.5:
			return
		var c := Puffer.new()
		c.terrain = t
		c.player = pl
		parent.add_child(c)
		var a := Game.rng.randf() * TAU
		# around where the player actually is: a boat starts at the nearest water,
		# which could put it right beside a puffer placed around the spawn point
		var s := Vector2(pl.global_position.x, pl.global_position.z) if pl != null else t.spawn
		var p := Vector2(s.x + cos(a) * 60.0, s.y + sin(a) * 60.0)
		c.global_position = Vector3(p.x, t.height(p.x, p.y) + 0.1, p.y)

	func _init() -> void:
		collision_layer = 4
		collision_mask = 1
		add_to_group("enemies")

	# a round lump built from stacked slices
	func _ball(st: SurfaceTool, center: Vector3, r: float, col: Color) -> void:
		const SLICES := 6
		for i in SLICES:
			var a0 := -PI / 2.0 + PI * i / SLICES
			var a1 := -PI / 2.0 + PI * (i + 1) / SLICES
			var y0 := sin(a0) * r
			var y1 := sin(a1) * r
			MeshKit.cyl(st, Transform3D(Basis(), center + Vector3(0, (y0 + y1) / 2.0, 0)),
				maxf(0.02, cos(a0) * r), maxf(0.02, cos(a1) * r), y1 - y0, 10, col)

	func _ready() -> void:
		var st := MeshKit.begin()
		var green := Color(0.3, 0.62, 0.24)
		var orange := Color(0.95, 0.55, 0.12)
		var dark := Color(0.05, 0.1, 0.05)
		var core := Vector3(0, 0.68, 0)
		_ball(st, core, 0.54, green)
		# spikes all round the back and sides, leaving the face clear
		for d in [Vector3(1, 0.2, 0), Vector3(-1, 0.2, 0), Vector3(0.6, 0.1, 0.8), Vector3(-0.6, 0.1, 0.8),
				Vector3(0, 0.3, 1), Vector3(0.5, 0.9, 0.4), Vector3(-0.5, 0.9, 0.4), Vector3(0, 0.7, 0.7)]:
			var n: Vector3 = d.normalized()
			MeshKit.cyl(st, Transform3D(Basis(Quaternion(Vector3.UP, n)), core + n * 0.66),
				0.11, 0.015, 0.34, 6, orange)
		# two eyes of different sizes on short stalks
		for e in [[Vector3(-0.21, 1.42, -0.24), 0.17], [Vector3(0.24, 1.3, -0.3), 0.12]]:
			var at: Vector3 = e[0]
			var r: float = e[1]
			MeshKit.cyl(st, Transform3D(Basis(), Vector3(at.x, (at.y + 1.1) / 2.0, at.z)),
				0.05, 0.04, at.y - 1.1, 6, green * 0.8)
			_ball(st, at, r, Color(0.96, 0.96, 0.9))
			MeshKit.box(st, Transform3D(Basis(), at + Vector3(0, -0.01, -r)), Vector3(r * 0.6, r * 0.6, 0.03), dark)
		# zig-zag grimace
		for i in 4:
			MeshKit.box(st, Transform3D(Basis(Vector3.BACK, deg_to_rad(35.0 if i % 2 == 0 else -35.0)),
				Vector3(-0.19 + i * 0.127, 0.56, -0.54)), Vector3(0.16, 0.045, 0.03), dark)
		# stubby feet
		for sx in [-1.0, 1.0]:
			MeshKit.box(st, Transform3D(Basis(), Vector3(sx * 0.24, 0.09, -0.08)), Vector3(0.24, 0.18, 0.38), orange * 0.7)
		_body = MeshInstance3D.new()
		_body.mesh = MeshKit.commit(st, MeshKit.mat_vcol())
		_mat = StandardMaterial3D.new()
		_mat.vertex_color_use_as_albedo = true
		_body.material_override = _mat
		add_child(_body)
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = Vector3(0.95, 1.5, 0.95)
		shape.shape = box
		shape.position = Vector3(0, 0.75, 0)
		add_child(shape)

	func _physics_process(delta: float) -> void:
		var gp := global_position
		var to_p := player.global_position - gp
		var d := Vector2(to_p.x, to_p.z).length()
		var near := to_p.length()   # an aircraft overhead is not in reach
		if _fuse >= 0.0:
			_fuse -= delta
			_body.scale = Vector3.ONE * (1.0 + clampf(1.5 - _fuse, 0.0, 1.5) * 0.3)
			_mat.albedo_color = Color(3, 3, 3) if fmod(_fuse, 0.24) < 0.12 else Color(1, 1, 1)
			if _fuse <= 0.0:
				var fx: FxPool = get_tree().get_first_node_in_group("fx")
				if fx:
					fx.explosion(gp + Vector3(0, 0.8, 0), true, player.global_position)
				if player.has_method("take_damage") and near < 9.0:
					player.take_damage(20.0, gp)
				queue_free()
			return
		if d < 60.0:
			if d > 0.5:
				look_at(Vector3(player.global_position.x, gp.y, player.global_position.z), Vector3.UP)   # face is at -Z
			var dir := Vector3(to_p.x, 0, to_p.z).normalized()
			var ty := terrain.height(gp.x, gp.z) + 0.05
			velocity = dir * 3.4 + Vector3(0, clampf((ty - gp.y) / delta, -10, 10), 0)
			move_and_slide()
			_waddle += delta * 9.0
			_body.rotation.z = sin(_waddle) * 0.14
		if near < 6.0:
			_fuse = 1.5
			Sfx.play_at("static_loop", gp, 2.0, 2.2, 60.0)  # the hiss
			Sfx.vo("vo_creeper", 2, 60.0)

	func take_damage(_a: float, at: Vector3) -> void:
		Sfx.play_at("hit", at, -8.0)
		var fx: FxPool = get_tree().get_first_node_in_group("fx")
		if fx:
			fx.debris_burst(global_position + Vector3(0, 1, 0), 5, Color(0.3, 0.6, 0.3))
		queue_free()


# ============================================================ Giant baby
# The villain of the baby-room level: horns, glowing eyes, and it comes after
# you. It turns slowly and stops to laugh after landing a stomp, so it can be
# dodged and escaped. Attackable like any other enemy_light.gd body
# (hp/take_damage/"enemies" group).
# In co-op the host owns the boss; the guest follows the host's copy, so both
# see the same one hunt and fall.
class GiantBaby:
	extends CharacterBody3D

	var terrain: Terrain
	var player: Node3D
	var hp := 1.0
	var _step_t := 0.0
	var _legs: Array = []
	var _phase := 0.0
	var _dead := false
	var _contact_cd := 0.0
	var _topple: Tween = null
	var _wake := 0.0     # glares for a moment before it comes for you
	var _gloat := 0.0    # stands and laughs after a hit
	var _voice_cd := 0.0
	var _send_t := 0.0
	var _host_pos := Vector3.ZERO
	var _host_yaw := 0.0
	var _host_age := INF   # seconds since the host last described its boss
	const START := Vector3(60, 0, -60)
	const WAKE_TIME := 5.0
	const GLOAT_TIME := 2.5
	const TURN_RATE := 1.1    # radians per second
	const HOLD_DIST := 7.0    # close enough: stands over you and stomps
	const HOST_TIMEOUT := 1.0

	static func spawn(parent: Node3D, t: Terrain, pl: Node3D) -> GiantBaby:
		var b := GiantBaby.new()
		b.terrain = t
		b.player = pl
		parent.add_child(b)
		b.global_position = START
		return b

	func _init() -> void:
		collision_layer = 4
		collision_mask = 1
		add_to_group("enemies")
		add_to_group("level_boss")

	func _ready() -> void:
		hp = Tune.v("baby_hp")
		_wake = WAKE_TIME
		var skin := Color(0.95, 0.78, 0.65)
		var onesie := Color(0.3, 0.1, 0.36)
		var hair := Color(0.28, 0.02, 0.02)
		var mouth := Color(0.2, 0.03, 0.04)
		var st := MeshKit.begin()
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, 26.0, 0)), 11.0, 9.0, 20.0, 12, onesie)
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, 42.0, 0)), 8.0, 7.5, 13.0, 12, skin)
		# red diamond on the chest
		MeshKit.box(st, Transform3D(Basis(Vector3.BACK, deg_to_rad(45)), Vector3(0, 29.0, -9.7)), Vector3(4.0, 4.0, 0.6), Color(0.75, 0.1, 0.1))
		# angry brows, a wide grin with fangs, two horn-shaped curls
		for sx in [-1.0, 1.0]:
			MeshKit.box(st, Transform3D(Basis(Vector3.BACK, sx * deg_to_rad(24)), Vector3(sx * 2.8, 45.6, -8.0)), Vector3(4.2, 1.0, 0.6), hair)
			MeshKit.box(st, Transform3D(Basis(Vector3.BACK, sx * deg_to_rad(35)), Vector3(sx * 3.4, 40.3, -7.8)), Vector3(1.8, 0.8, 0.5), mouth)
			MeshKit.cyl(st, Transform3D(Basis(Vector3.BACK, PI), Vector3(sx * 1.6, 39.6, -8.35)), 0.45, 0.04, 1.3, 6, Color(0.95, 0.95, 0.9))
			MeshKit.cyl(st, Transform3D(Basis(Vector3.BACK, -sx * 0.6), Vector3(sx * 6.2, 50.0, -4.0)), 2.0, 0.08, 7.5, 8, hair)
		MeshKit.box(st, Transform3D(Basis(), Vector3(0, 39.4, -7.9)), Vector3(5.6, 1.9, 0.5), mouth)
		# arms reaching out to grab
		for sx in [-1.0, 1.0]:
			MeshKit.cyl(st, Transform3D(Basis(Vector3.RIGHT, deg_to_rad(-70)), Vector3(sx * 11.0, 32.0, -5.0)), 2.6, 2.2, 12.0, 8, skin)
		var body := MeshInstance3D.new()
		body.mesh = MeshKit.commit(st, MeshKit.mat_vcol(0.85))
		add_child(body)
		# glowing eyes
		var est := MeshKit.begin()
		for sx in [-1.0, 1.0]:
			MeshKit.box(est, Transform3D(Basis(), Vector3(sx * 2.7, 43.6, -7.8)), Vector3(2.0, 1.4, 0.5), Color(1.0, 0.02, 0.0))
		var eye_mat := MeshKit.mat_vcol()
		eye_mat = eye_mat.duplicate()
		eye_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		var eyes := MeshInstance3D.new()
		eyes.mesh = MeshKit.commit(est, eye_mat)
		add_child(eyes)
		for sx in [-1.0, 1.0]:
			var leg := Node3D.new()
			leg.position = Vector3(sx * 5.0, 16.0, 0)
			var lst := MeshKit.begin()
			MeshKit.cyl(lst, Transform3D(Basis(), Vector3(0, -8.0, 0)), 3.4, 3.0, 16.0, 10, skin)
			MeshKit.box(lst, Transform3D(Basis(), Vector3(0, -16.5, -1.8)), Vector3(6.0, 2.6, 9.5), skin)
			var lm := MeshInstance3D.new()
			lm.mesh = MeshKit.commit(lst, MeshKit.mat_vcol(0.85))
			leg.add_child(lm)
			add_child(leg)
			_legs.append(leg)
		# single tall capsule for the whole body — matches the "one hitbox"
		# idiom the other light enemies use for their whole mesh
		var shape := CollisionShape3D.new()
		var cap := CapsuleShape3D.new()
		cap.radius = 9.0
		cap.height = 44.0
		shape.shape = cap
		shape.position = Vector3(0, 24.0, 0)
		add_child(shape)
		Game.game_restarted.connect(_on_restart)

	# A new run gets the boss back, standing and at full health.
	func _on_restart() -> void:
		_revive()
		global_position = START
		rotation = Vector3.ZERO
		_wake = WAKE_TIME
		_gloat = 0.0
		_contact_cd = 0.0
		_host_age = INF

	func _revive() -> void:
		if _topple:
			_topple.kill()
			_topple = null
		hp = Tune.v("baby_hp")
		if _dead:
			_dead = false
			add_to_group("enemies")
			collision_layer = 4
		rotation.x = 0.0

	static func _coop_guest() -> bool:
		return Game.mode == Game.Mode.COOP and NetManager.active() and not NetManager.hosting

	func _following_host() -> bool:
		return _coop_guest() and _host_age < HOST_TIMEOUT

	# The host's word on where its boss is and whether it is still standing.
	func host_state(pos: Vector3, yaw: float, dead: bool) -> void:
		var first := _host_age == INF
		_host_pos = pos
		_host_yaw = yaw
		_host_age = 0.0
		if first:
			global_position = pos
			rotation.y = yaw
		if dead and not _dead:
			_die(false)
		elif not dead and _dead:
			_revive()

	func _say(clip: String, pitch := 1.0) -> void:
		Sfx.play_at(clip, global_position + Vector3(0, 40, 0), 8.0, pitch, 500.0)
		_voice_cd = 4.0

	func _process(delta: float) -> void:
		_host_age += delta
		_voice_cd = maxf(0.0, _voice_cd - delta)
		if Game.mode == Game.Mode.COOP and NetManager.hosting:
			_send_t -= delta
			if _send_t <= 0.0:
				_send_t = 0.2
				NetManager.send_boss_state(global_position, rotation.y, _dead)
		if _dead:
			return
		var gp := global_position
		var moved := 0.0
		if _following_host():
			global_position = gp.lerp(_host_pos, clampf(8.0 * delta, 0.0, 1.0))
			rotation.y = lerp_angle(rotation.y, _host_yaw, clampf(8.0 * delta, 0.0, 1.0))
			moved = Vector2(global_position.x - gp.x, global_position.z - gp.z).length()
			_wake = maxf(0.0, _wake - delta)
			_gloat = maxf(0.0, _gloat - delta)
		else:
			moved = _hunt(delta)
		global_position.y = terrain.height(global_position.x, global_position.z)
		if moved > 0.001:
			_phase += delta * 2.2
			for i in _legs.size():
				_legs[i].position.z = sin(_phase + i * PI) * 3.0
				_legs[i].position.y = 16.0 + maxf(0.0, sin(_phase + i * PI)) * 2.2
		if _wake > 0.0 or _gloat > 0.0 or not Game.alive:
			return
		# footfalls: BOOM boom, haptics, dust, squash check
		_step_t -= delta
		if _step_t <= 0.0:
			_step_t = 1.45
			_stomp()
		_check_contact_damage(delta)

	# Turn toward the player and walk the way it is facing. Returns how far it
	# walked. Waking up and gloating turn without walking.
	func _hunt(delta: float) -> float:
		var waking := _wake > 0.0
		if waking:
			_wake -= delta
			if _wake <= 0.0:
				_say("char_baby_5")   # "Nap time is over"
		_gloat = maxf(0.0, _gloat - delta)
		var to := player.global_position - global_position
		to.y = 0.0
		var dist := to.length()
		if dist > 0.5:
			rotation.y = rotate_toward(rotation.y, atan2(-to.x, -to.z), TURN_RATE * delta)   # face is at -Z
		if waking or _gloat > 0.0 or not Game.alive or dist <= HOLD_DIST:
			return 0.0
		var step := -global_transform.basis.z * Tune.v("baby_speed") * delta
		var next := Vector2(global_position.x + step.x, global_position.z + step.z)
		next = next.limit_length(terrain.arena_radius - 10.0)
		var walked := next.distance_to(Vector2(global_position.x, global_position.z))
		global_position = Vector3(next.x, global_position.y, next.y)
		return walked

	# Standing next to or under the baby hurts between stomps too (Alex, live
	# playtest 2026-07-06: "the baby in the baby room can't seem to crush me").
	const CONTACT_RADIUS := 11.0   # capsule radius (9.0) + a small margin
	const CONTACT_PERIOD := 0.6
	func _check_contact_damage(delta: float) -> void:
		_contact_cd = maxf(0.0, _contact_cd - delta)
		if _contact_cd > 0.0 or not player.has_method("take_damage"):
			return
		if player.global_position.y - global_position.y > 48.0:
			return   # flying over the top of its head (body is ~46 m tall)
		var d := Vector2(global_position.x, global_position.z).distance_to(
			Vector2(player.global_position.x, player.global_position.z))
		if d < CONTACT_RADIUS:
			_contact_cd = CONTACT_PERIOD
			player.take_damage(Tune.v("baby_contact_dmg"), global_position)
			if player.has_method("_rumble"):
				player._rumble(0.4, 0.1)
			print("[baby] contact damage, dist=", d)

	func _stomp() -> void:
		var gp := global_position
		Sfx.play_at("thud", gp, 8.0, 0.6, 500.0)
		var fx: FxPool = get_tree().get_first_node_in_group("fx")
		if fx:
			fx.dust(gp + Vector3(Game.rng.randf_range(-4, 4), 1.0, Game.rng.randf_range(-4, 4)), 3.0)
			fx.shockwave(gp, 1.4)
		var d := gp.distance_to(player.global_position)
		if player.has_method("_rumble"):
			player._rumble(clampf(1.0 - d / 120.0, 0.1, 1.0), 0.15)
		if d < 12.0 and player.has_method("take_damage"):
			player.take_damage(Tune.v("baby_step_dmg"), gp)
			_gloat = GLOAT_TIME
			_say("char_baby_3")   # the evil laugh
			print("[baby] stomp hit player, dist=", d)
		elif _voice_cd <= 0.0 and Game.rng.randf() < 0.25:
			_say("char_baby_%d" % (1 + Game.rng.randi() % 2))

	func take_damage(amount: float, at: Vector3) -> void:
		if _dead:
			return
		Sfx.play_at("hit", at, -4.0)
		var fx: FxPool = get_tree().get_first_node_in_group("fx")
		if fx:
			fx.debris_burst(at, 3, Color(0.9, 0.8, 0.7))
		if _following_host():
			return   # only the host's copy keeps score of the damage
		hp -= amount
		if hp <= 0.0:
			_die()

	func _die(scored := true) -> void:
		_dead = true
		remove_from_group("enemies")
		collision_layer = 0
		_say("char_baby_4", 0.9)   # "that is no fair"
		Sfx.vo("vo_kill", 1, 10.0)
		var fx: FxPool = get_tree().get_first_node_in_group("fx")
		if fx:
			fx.explosion(global_position + Vector3(0, 8, 0), false, player.global_position)
			fx.dust(global_position + Vector3(0, 2, 0), 6.0)
			fx.shockwave(global_position, 3.0)
		Sfx.play_at("thud", global_position, 10.0, 0.4, 600.0)
		if scored:
			Game.add_score(300, global_position)
		# topple and go still: tips onto its back over ~1s, then a
		# ground-shake thud when it lands
		_topple = create_tween()
		_topple.tween_property(self, "rotation:x", PI / 2.0, 1.0).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
		_topple.tween_callback(func():
			var lf: FxPool = get_tree().get_first_node_in_group("fx")
			if lf:
				lf.shockwave(global_position, 4.0)
				lf.dust(global_position + Vector3(0, 1, 0), 8.0)
			Sfx.play_at("thud", global_position, 10.0, 0.3, 600.0))
