# Light enemy types: fast MG jeeps, infantry gunners (squads), and static
# mortar emplacements with high-arc whistling shells.
class_name EnemyLight
extends Object

const CRUSH_SPEED := 2.5

# Soldiers and jeeps lose against a moving hull (a soldier used to stop a tank).
# Returns true when `body` was flattened.
static func run_over(body: Object, speed: float) -> bool:
	if speed < CRUSH_SPEED:
		return false
	if body is Gunner or (body is Jeep and speed > CRUSH_SPEED * 1.6):
		var at: Vector3 = body.global_position
		body.take_damage(9999.0, at)
		Sfx.play_at("thud", at, 0.0, 1.2)
		return true
	return false


# ============================================================ Jeep
class Jeep:
	extends CharacterBody3D

	static var _mesh: ArrayMesh
	var terrain: Terrain
	var projectiles: Projectiles
	var fx: FxPool
	var player: Node3D
	var hp := 14.0
	var yaw := 0.0
	var spd := 0.0
	var orbit_dir := 1.0
	var burst := 0
	var shot_t := 0.0
	var engine_p: AudioStreamPlayer3D
	var _dead := false

	func _init(t: Terrain, p: Projectiles, f: FxPool, pl: Node3D) -> void:
		terrain = t
		projectiles = p
		fx = f
		player = pl
		collision_layer = 4
		collision_mask = 1
		add_to_group("enemies")

	static func _build() -> void:
		if _mesh:
			return
		var st := MeshKit.begin()
		# Darkened alongside enemy_tank.gd's same fix -- this level of tan
		# also washes toward near-white under the real environment's
		# sky-source ambient (see enemy_tank.gd's _build_meshes() comment).
		var body := Color(0.30, 0.28, 0.20)
		MeshKit.box(st, Transform3D(Basis(), Vector3(0, 0.75, 0)), Vector3(1.7, 0.55, 3.2), body)
		MeshKit.box(st, Transform3D(Basis(), Vector3(0, 1.15, 0.5)), Vector3(1.5, 0.35, 1.6), body * 0.9)
		MeshKit.box(st, Transform3D(Basis(Vector3.RIGHT, -0.4), Vector3(0, 1.15, -0.7)), Vector3(1.4, 0.5, 0.1), Color(0.25, 0.3, 0.35))
		for sx in [-0.8, 0.8]:
			for sz in [-1.05, 1.05]:
				MeshKit.cyl(st, Transform3D(Basis(Vector3(0, 0, 1), PI / 2), Vector3(sx, 0.4, sz)), 0.38, 0.38, 0.3, 8, Color(0.12, 0.12, 0.12))
		# gunner + MG on the back
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, 1.55, 0.9)), 0.16, 0.14, 0.5, 6, Color(0.35, 0.32, 0.25))
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, 1.95, 0.9)), 0.11, 0.11, 0.24, 6, Color(0.75, 0.6, 0.45))
		MeshKit.cyl(st, Transform3D(Basis(Vector3.RIGHT, PI / 2), Vector3(0, 1.7, 0.2)), 0.05, 0.04, 1.2, 6, Color(0.1, 0.1, 0.1))
		_mesh = MeshKit.commit(st, MeshKit.mat_vcol(0.85))

	func _ready() -> void:
		_build()
		var mi := MeshInstance3D.new()
		mi.mesh = _mesh
		add_child(mi)
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = Vector3(1.8, 1.6, 3.4)
		shape.shape = box
		shape.position = Vector3(0, 0.9, 0)
		add_child(shape)
		terrain.ignore_ground(self)
		yaw = Game.rng.randf() * TAU
		orbit_dir = 1.0 if Game.rng.randf() > 0.5 else -1.0
		engine_p = Sfx.make_loop_player("jeep_loop", self, -6.0)
		engine_p.play()
		shot_t = Game.rng.randf_range(2.0, 5.0)
		hp = Tune.v("jeep_hp")
		if Game.mutator == "balloon":
			Game.balloonize(self)
		elif Levels.cardboard:
			for c in get_children():
				if c is MeshInstance3D:
					c.material_override = MeshKit.mat_tex("res://assets/tex/cardboard.png", false, 0.95)

	func _physics_process(delta: float) -> void:
		if _dead:
			return
		var gp := global_position
		var to_p := player.global_position - gp
		var flat_d := Vector2(to_p.x, to_p.z).length()
		# orbit at ~45 m, faster than the tank
		var want := atan2(-to_p.x, -to_p.z) + orbit_dir * (PI / 2.0 + clampf((48.0 - flat_d) / 70.0, -0.6, 0.6))
		var dy := wrapf(want - yaw, -PI, PI)
		yaw += clampf(dy, -1.4 * delta, 1.4 * delta)
		spd = move_toward(spd, 11.0 * Game.diff(0.8, 1.0, 1.2) * Levels.mud_factor(gp), 6.0 * delta)
		var fwd := Vector3(-sin(yaw), 0, -cos(yaw))
		var target_y := terrain.height(gp.x, gp.z) + 0.05
		velocity = fwd * spd + Vector3(0, clampf((target_y - gp.y) / delta, -12.0, 12.0), 0)
		move_and_slide()
		var n := terrain.normal(global_position.x, global_position.z)
		var right := fwd.cross(n).normalized() * -1.0
		var fdir := n.cross(right).normalized() * -1.0
		basis = basis.slerp(Basis(right * -1.0, n, fdir * -1.0).orthonormalized(), clampf(6.0 * delta, 0.0, 1.0)).orthonormalized()
		engine_p.pitch_scale = 0.9 + spd / 22.0
		# MG bursts
		shot_t -= delta
		if shot_t <= 0.0 and Game.alive and flat_d < 110.0 * Game.detect_scale():
			if burst <= 0:
				burst = Game.rng.randi_range(3, 6)
			burst -= 1
			shot_t = 0.12 if burst > 0 else Game.rng.randf_range(1.8, 4.0) / Game.diff(0.7, 1.0, 1.4)
			var mpos := to_global(Vector3(0, 1.7, -0.4))
			var dir := (player.global_position + Vector3(0, 1.6, 0) - mpos).normalized()
			dir = dir.rotated(Vector3.UP, Game.rng.randf_range(-0.05, 0.05) / Game.diff(0.6, 1.0, 1.6))
			projectiles.fire(Projectiles.Kind.ENEMY_MG, mpos, dir * 190.0, [get_rid()], false)
			Sfx.play_at("mg", mpos, -6.0, 1.15)

	func take_damage(amount: float, at: Vector3) -> void:
		if _dead:
			return
		hp -= amount
		Sfx.play_at("hit", at, -8.0)
		if hp <= 0.0:
			_dead = true
			remove_from_group("enemies")
			collision_layer = 0
			engine_p.stop()
			var fxp: FxPool = get_tree().get_first_node_in_group("fx")
			if fxp:
				fxp.explosion(global_position + Vector3(0, 1, 0), false, player.global_position)
			Game.add_score(50, global_position)
			var vo_ok := Game.rng.randf() < 0.4
			if vo_ok:
				Sfx.vo("vo_kill", 1, 10.0)
			# flip the wreck
			rotation.z = PI * 0.9
			position.y += 0.6
			set_physics_process(false)
			get_tree().create_timer(14.0).timeout.connect(queue_free)


# ============================================================ Gunner (infantry)
# Same look as the players' AvatarRig, posed once with a shouldered rifle and baked
# into a single shared mesh, plus two legs that swing while walking: 3 draw calls a
# soldier instead of 18, and no arm solving every physics frame for a pose that
# never changes.
class Gunner:
	extends CharacterBody3D

	const UNIFORM := Color(0.35, 0.36, 0.28)
	# authored pose: eye height, and both hands on a rifle pointing at -Z (forward)
	const HEAD_LOCAL := Transform3D(Basis(), Vector3(0, 1.62, 0))
	const HAND_L_LOCAL := Transform3D(Basis(), Vector3(0.02, 1.26, -0.42))
	const HAND_R_LOCAL := Transform3D(Basis(), Vector3(0.12, 1.24, -0.20))
	const HIP_Y := 0.78
	static var _body_mesh: ArrayMesh
	static var _leg_mesh: ArrayMesh

	var terrain: Terrain
	var projectiles: Projectiles
	var player: Node3D
	var hp := 6.0
	var shot_t := 2.0
	var wander := Vector2.ZERO
	var _legs: Array[MeshInstance3D] = []
	var _stride := 0.0
	var _dead := false

	func _init(t: Terrain, p: Projectiles, pl: Node3D) -> void:
		terrain = t
		projectiles = p
		player = pl
		collision_layer = 4
		collision_mask = 1
		add_to_group("enemies")

	# Builds the soldier's parts under `body` (which must be in the tree) and returns
	# the legs. Also used for the co-op guest's copies (net.gd).
	static func dress(body: Node3D) -> Array[MeshInstance3D]:
		if _body_mesh == null:
			var av := AvatarRig.new()
			body.add_child(av)
			av.configure(AvatarRig.Mode.SEATED, UNIFORM)   # no floating coat hem: these have legs
			var rst := MeshKit.begin()
			var gun := Color(0.05, 0.045, 0.04)
			MeshKit.box(rst, Transform3D(Basis(), Vector3(0, 0.03, -0.12)), Vector3(0.05, 0.09, 0.52), gun)
			MeshKit.cyl(rst, Transform3D(Basis(Vector3.RIGHT, PI / 2), Vector3(0, 0.05, -0.62)), 0.02, 0.018, 0.55, 6, gun)
			MeshKit.box(rst, Transform3D(Basis(), Vector3(0, -0.08, -0.16)), Vector3(0.035, 0.14, 0.06), gun)
			var rifle := MeshInstance3D.new()
			rifle.mesh = MeshKit.commit(rst, MeshKit.mat_vcol(0.9))
			av.hand_r_node().add_child(rifle)
			av.update_live(10.0, HEAD_LOCAL, HAND_L_LOCAL, HAND_R_LOCAL)
			_body_mesh = MeshKit.bake(av)
			av.free()
			var lst := MeshKit.begin()
			var cloth := UNIFORM.darkened(0.25).srgb_to_linear()
			MeshKit.cyl(lst, Transform3D(Basis(), Vector3(0, -0.36, 0)), 0.065, 0.085, 0.74, 7, cloth)
			MeshKit.box(lst, Transform3D(Basis(), Vector3(0, -0.72, -0.04)), Vector3(0.12, 0.12, 0.27), gun)
			_leg_mesh = MeshKit.commit(lst, MeshKit.mat_vcol(0.8))
		var torso := MeshInstance3D.new()
		torso.mesh = _body_mesh
		body.add_child(torso)
		var legs: Array[MeshInstance3D] = []
		for sx in [-0.09, 0.09]:
			var leg := MeshInstance3D.new()
			leg.mesh = _leg_mesh
			leg.position = Vector3(sx, HIP_Y, 0)
			body.add_child(leg)
			legs.append(leg)
		return legs

	func _ready() -> void:
		_legs = dress(self)
		if Game.mutator == "balloon":
			Game.balloonize(self)
		elif Levels.army_green:
			# little green army man: monochrome + the iconic base
			var gm := StandardMaterial3D.new()
			gm.albedo_color = Color(0.25, 0.5, 0.22)
			gm.roughness = 0.4
			_recolor(self, gm)
			var base := MeshInstance3D.new()
			var bm := CylinderMesh.new()
			bm.top_radius = 0.55
			bm.bottom_radius = 0.6
			bm.height = 0.1
			bm.radial_segments = 10
			base.mesh = bm
			base.material_override = gm
			base.position = Vector3(0, 0.05, 0)
			add_child(base)
		elif Levels.cardboard:
			_recolor(self, MeshKit.mat_tex("res://assets/tex/cardboard.png", false, 0.95))
		var shape := CollisionShape3D.new()
		var cap := BoxShape3D.new()
		cap.size = Vector3(0.6, 1.7, 0.6)
		shape.shape = cap
		shape.position = Vector3(0, 0.85, 0)
		add_child(shape)
		terrain.ignore_ground(self)
		shot_t = Game.rng.randf_range(1.5, 4.0)
		hp = Tune.v("gunner_hp")
		wander = Vector2(Game.rng.randf_range(-1, 1), Game.rng.randf_range(-1, 1)).normalized()

	static func _recolor(node: Node, mat: Material) -> void:
		if node is MeshInstance3D:
			node.material_override = mat
		for c in node.get_children():
			_recolor(c, mat)

	func _physics_process(delta: float) -> void:
		if _dead:
			return
		var gp := global_position
		var to_p := player.global_position - gp
		var flat_d := Vector2(to_p.x, to_p.z).length()
		if flat_d > 0.5:   # run over: nothing to face
			look_at(Vector3(player.global_position.x, gp.y, player.global_position.z), Vector3.UP)
		# shuffle sideways a bit, keep ~50 m
		var mv := Vector3.ZERO
		if flat_d > 70.0:
			mv = Vector3(to_p.x, 0, to_p.z).normalized() * 2.2
		elif flat_d < 35.0:
			mv = -Vector3(to_p.x, 0, to_p.z).normalized() * 2.4
		var target_y := terrain.height(gp.x, gp.z) + 0.02
		velocity = mv + Vector3(0, clampf((target_y - gp.y) / delta, -10.0, 10.0), 0)
		move_and_slide()
		var moving := Vector2(velocity.x, velocity.z).length() > 0.5
		_stride = _stride + delta * 8.0 if moving else 0.0
		for i in 2:
			_legs[i].rotation.x = sin(_stride + i * PI) * 0.55
		shot_t -= delta
		if shot_t <= 0.0 and Game.alive and flat_d < 90.0 * Game.detect_scale():
			shot_t = Game.rng.randf_range(1.6, 3.2) / Game.diff(0.7, 1.0, 1.4)
			var mpos := to_global(Vector3(0.12, 1.29, -1.1))
			var dir := (player.global_position + Vector3(0, 1.7, 0) - mpos).normalized()
			dir = dir.rotated(Vector3.UP, Game.rng.randf_range(-0.04, 0.04))
			projectiles.fire(Projectiles.Kind.ENEMY_MG, mpos, dir * 170.0, [get_rid()], false)
			Sfx.play_at("rifle", mpos, -4.0)

	func take_damage(amount: float, at: Vector3) -> void:
		if _dead:
			return
		hp -= amount
		if hp <= 0.0:
			_dead = true
			remove_from_group("enemies")
			collision_layer = 0
			Game.add_score(25, global_position)
			Sfx.play_at("hit", at, -12.0, 0.8)
			var tw := create_tween()
			tw.tween_property(self, "rotation:x", PI / 2 * (1 if Game.rng.randf() > 0.5 else -1), 0.4).set_ease(Tween.EASE_IN)
			set_physics_process(false)
			get_tree().create_timer(10.0).timeout.connect(queue_free)


# ============================================================ Mortar emplacement
class Mortar:
	extends CharacterBody3D

	static var _mesh: ArrayMesh
	var terrain: Terrain
	var projectiles: Projectiles
	var fx: FxPool
	var player: Node3D
	var hp := 22.0
	var fire_t := 6.0
	var _dead := false

	func _init(t: Terrain, p: Projectiles, f: FxPool, pl: Node3D) -> void:
		terrain = t
		projectiles = p
		fx = f
		player = pl
		collision_layer = 4
		collision_mask = 0
		add_to_group("enemies")

	static func _build() -> void:
		if _mesh:
			return
		var st := MeshKit.begin()
		MeshKit.cyl(st, Transform3D(Basis(), Vector3(0, 0.15, 0)), 1.5, 1.3, 0.3, 10, Color(0.4, 0.38, 0.3))
		MeshKit.cyl(st, Transform3D(Basis(Vector3.RIGHT, deg_to_rad(-65)), Vector3(0, 0.9, 0.2)), 0.14, 0.16, 1.6, 8, Color(0.2, 0.2, 0.2))
		MeshKit.box(st, Transform3D(Basis(), Vector3(0.7, 0.5, -0.5)), Vector3(0.5, 0.6, 0.7), Color(0.3, 0.3, 0.24))
		# sandbags ring
		for i in 8:
			var a := TAU * i / 8.0
			MeshKit.box(st, Transform3D(Basis(Vector3.UP, a), Vector3(cos(a) * 2.0, 0.3, sin(a) * 2.0)), Vector3(1.1, 0.55, 0.5), Color(0.62, 0.55, 0.4))
		_mesh = MeshKit.commit(st, MeshKit.mat_vcol(0.95))

	func _ready() -> void:
		_build()
		var mi := MeshInstance3D.new()
		mi.mesh = _mesh
		add_child(mi)
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = Vector3(4.0, 1.6, 4.0)
		shape.shape = box
		shape.position = Vector3(0, 0.8, 0)
		add_child(shape)
		fire_t = Game.rng.randf_range(4.0, 8.0)
		hp = Tune.v("mortar_hp")

	func _physics_process(delta: float) -> void:
		if _dead:
			return
		fire_t -= delta
		var to_p := player.global_position - global_position
		var flat_d := Vector2(to_p.x, to_p.z).length()
		if fire_t <= 0.0 and Game.alive and flat_d < 220.0 * maxf(Game.detect_scale(), 0.5) and flat_d > 25.0:
			fire_t = Game.rng.randf_range(7.0, 11.0) / Game.diff(0.7, 1.0, 1.35)
			_lob()

	func _lob() -> void:
		# high-arc solution (the "mortar branch"): theta = (PI - asin(gR/v^2)) / 2
		var target: Vector3 = player.global_position
		var pvel = player.get("velocity")
		if pvel is Vector3:
			target += pvel * 2.5
		var mpos := global_position + Vector3(0, 1.5, 0)
		var to := target - mpos
		var flat := Vector2(to.x, to.z).length()
		var v := 52.0
		var g := 9.8
		var sin2 := clampf(g * flat / (v * v), 0.0, 1.0)
		var ang := (PI - asin(sin2)) / 2.0
		var dir_flat := Vector3(to.x, 0, to.z).normalized()
		dir_flat = dir_flat.rotated(Vector3.UP, Game.rng.randf_range(-0.05, 0.05) / Game.diff(0.6, 1.0, 1.5))
		var vel := dir_flat * cos(ang) * v + Vector3.UP * sin(ang) * v
		projectiles.fire(Projectiles.Kind.MORTAR, mpos, vel, [get_rid()], false)
		fx.muzzle_flash(mpos, 1.0)
		Sfx.play_at("mortar_launch", mpos, 2.0)

	func take_damage(amount: float, at: Vector3) -> void:
		if _dead:
			return
		hp -= amount
		Sfx.play_at("hit", at, -8.0)
		if hp <= 0.0:
			_dead = true
			remove_from_group("enemies")
			collision_layer = 0
			Game.add_score(75, global_position)
			var fxp: FxPool = get_tree().get_first_node_in_group("fx")
			if fxp:
				fxp.explosion(global_position + Vector3(0, 0.8, 0), true, player.global_position)
			for c in get_children():
				if c is MeshInstance3D:
					var m := StandardMaterial3D.new()
					m.albedo_color = Color(0.1, 0.09, 0.08)
					c.material_override = m
			set_physics_process(false)
			get_tree().create_timer(20.0).timeout.connect(queue_free)
