# Combat feedback and rewards: kill popups and streaks, a marker pointing at
# incoming fire, and supply crates dropped by destroyed enemies (solo).
# One per mission; main.gd adds it to the level's world node, so it dies with it.
class_name HitFeedback
extends Node3D

const STREAK_WINDOW := 6.0
const STREAK_BONUS := 50
const STREAK_NAMES := {2: "DOUBLE KILL", 3: "TRIPLE KILL", 4: "QUAD KILL", 5: "RAMPAGE!"}
const CRATE_CHANCE := 0.25
const CRATE_MIN_POINTS := 75   # infantry pots and props do not drop anything
const MAX_CRATES := 3
const MARKER_TIME := 1.2
const MARKER_DEPTH := 0.7
const MARKER_RADIUS := 0.2
const ARROW_RADIUS := 0.26
const IN_VIEW := deg_to_rad(32.0)

var main: Node3D
var streak := 0
var _streak_left := 0.0
var _popups: Array[Label3D] = []
var _popup_age: Array[float] = []
var _next_popup := 0
var _marker: MeshInstance3D
var _marker_mat: StandardMaterial3D
var _marker_left := 0.0
var _marker_source := Vector3.ZERO
var _hit_cross: Label3D        # "that one landed", for hits that do not kill
var _hit_cross_left := 0.0
var _hit_cue_wait := 0.0
var _tags: Array[Label3D] = []        # name and distance over the last enemies
var _arrows: Array[MeshInstance3D] = []   # and an arrow when they are out of view
var _rng := RandomNumberGenerator.new()

func _init(main_node: Node3D) -> void:
	main = main_node

func _ready() -> void:
	_rng.randomize()
	Game.scored.connect(_on_scored)
	Game.player_hit.connect(_on_player_hit)
	for i in 6:
		_popups.append(_world_label(56))
		_popup_age.append(0.0)
	_hit_cross = _world_label(64)
	_hit_cross.text = "X"
	if main.get("projectiles"):
		main.projectiles.enemy_hit.connect(_on_enemy_hit)
	_marker_mat = _arrow_mat(Color(1.0, 0.18, 0.1, 0.9))
	_marker = _arrow(_marker_mat)
	var amber := _arrow_mat(Color(1.0, 0.7, 0.15, 0.85))
	for i in 2:
		_arrows.append(_arrow(amber))
		var tag := _world_label(40)
		tag.modulate = Color(1.0, 0.75, 0.25)
		_tags.append(tag)

func _world_label(font: int) -> Label3D:
	var label := Label3D.new()
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.fixed_size = true    # readable at any range
	label.no_depth_test = true
	label.pixel_size = 0.0007
	label.font_size = font
	label.outline_size = 14
	label.render_priority = 12
	label.outline_render_priority = 11
	label.visible = false
	add_child(label)
	return label

func _arrow_mat(col: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = col
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.no_depth_test = true
	m.render_priority = 15
	return m

func _arrow(mat: StandardMaterial3D) -> MeshInstance3D:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for p in [Vector3(0.0, 0.04, 0.0), Vector3(0.035, -0.012, 0.0), Vector3(-0.035, -0.012, 0.0)]:
		st.add_vertex(p)
	var arrow := MeshInstance3D.new()
	arrow.mesh = st.commit()
	arrow.material_override = mat
	arrow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	arrow.top_level = true
	arrow.visible = false
	add_child(arrow)
	return arrow

func popup(text: String, at: Vector3, col: Color) -> void:
	var label := _popups[_next_popup]
	_popup_age[_next_popup] = 0.0
	_next_popup = (_next_popup + 1) % _popups.size()
	label.text = text
	label.modulate = col
	label.outline_modulate = Color(0, 0, 0, 0.8)
	label.global_position = at + Vector3(0, 2.6, 0)
	label.visible = true

func _camera() -> Camera3D:
	return main.rig.get("camera") if main.rig else null

func _rumble(amp: float, dur: float) -> void:
	if main.rig is XRRig:
		main.rig.hand_l.pulse(amp, dur)
		main.rig.hand_r.pulse(amp, dur)

func _on_scored(points: int, at: Vector3) -> void:
	if points < 0:
		popup("%d" % points, at, Color(1.0, 0.35, 0.3))
		return
	streak = streak + 1 if _streak_left > 0.0 else 1
	_streak_left = STREAK_WINDOW
	var text := "+%d" % points
	if streak >= 2:
		var bonus := STREAK_BONUS * (mini(streak, 5) - 1)
		text = "%s\n+%d" % [STREAK_NAMES[mini(streak, 5)], points + bonus]
		Game.add_score(bonus)
		Sfx.play_ui("sting_wave" if streak >= 3 else "ui_select", -8.0)
	else:
		Sfx.play_ui("ui_select", -6.0)
	popup(text, at, Color(1.0, 0.85, 0.25))
	_rumble(0.4, 0.07)
	_maybe_drop(points, at)

func _on_player_hit(from: Vector3) -> void:
	_marker_source = from
	_marker_left = MARKER_TIME
	_marker.visible = true
	_place_marker()

# Screen-style bearing: top = ahead, right = right, bottom = behind.
func _place_marker() -> void:
	var cam := _camera()
	if cam:
		_point(_marker, cam, _marker_source, MARKER_RADIUS)

func _point(arrow: Node3D, cam: Camera3D, at: Vector3, radius: float) -> void:
	var local := cam.global_transform.affine_inverse() * at
	var bearing := atan2(local.x, -local.z)
	var offset := Vector3(sin(bearing) * radius, cos(bearing) * radius, -MARKER_DEPTH)
	arrow.global_transform = cam.global_transform * Transform3D(Basis(Vector3.BACK, -bearing), offset)

func _on_enemy_hit(at: Vector3, kind: int) -> void:
	_hit_cross.global_position = at
	_hit_cross.visible = true
	_hit_cross_left = 0.25
	if _hit_cue_wait > 0.0:
		return
	_hit_cue_wait = 0.12     # the machine gun lands ten a second
	_rumble(0.12 if kind == Projectiles.Kind.MG else 0.3, 0.04)
	Sfx.play_ui("click", -14.0 if kind == Projectiles.Kind.MG else -6.0)

static func enemy_name(n: Node) -> String:
	if n is EnemyTank:
		return "COMMANDER" if n.commander else "TANK"
	if n is EnemyPlane:
		return "PLANE"
	if n is EnemyShip:
		return "WARSHIP"
	if n is EnemyLight.Jeep:
		return "JEEP"
	if n is EnemyLight.Mortar:
		return "MORTAR"
	return "SOLDIER"

func _update_stragglers() -> void:
	var left: Array[Node3D] = []
	var cam := _camera()
	var em := get_tree().get_first_node_in_group("enemy_manager") as EnemyManager
	if em and cam and Game.alive and Game.ui_visible and Game.mode != Game.Mode.VERSUS:
		left = em.stragglers()
	for i in _tags.size():
		var on := i < left.size()
		_tags[i].visible = on
		_arrows[i].visible = false
		if not on:
			continue
		var at := left[i].global_position + Vector3(0, 3.0, 0)
		_tags[i].global_position = at
		_tags[i].text = "%s %d m" % [enemy_name(left[i]), int(cam.global_position.distance_to(at))]
		if (-cam.global_basis.z).angle_to(at - cam.global_position) > IN_VIEW:
			_arrows[i].visible = true
			_point(_arrows[i], cam, at, ARROW_RADIUS)

func _maybe_drop(points: int, at: Vector3) -> void:
	if Game.mode != Game.Mode.SOLO or points < CRATE_MIN_POINTS:
		return
	if points == EnemyTank.COMMANDER_POINTS:
		drop_crate(at, SupplyCrate.Kind.REPAIR)      # always, whatever else is lying about
		return
	if _rng.randf() > CRATE_CHANCE:
		return
	if get_tree().get_nodes_in_group("supply_crates").size() >= MAX_CRATES:
		return
	var kind := SupplyCrate.Kind.REPAIR if _rng.randf() < (0.75 if Game.hp < 60.0 else 0.4) \
		else SupplyCrate.Kind.AMMO
	drop_crate(at, kind)

# Returns null where a crate could never be reached (over lava).
func drop_crate(at: Vector3, kind: int) -> SupplyCrate:
	var ground: float = main.terrain.height(at.x, at.z)
	if Levels.current.has("lava_y") and ground < float(Levels.current["lava_y"]) + 0.8:
		return null
	var crate := SupplyCrate.new(main, self, kind)
	add_child(crate)
	crate.global_position = Vector3(at.x, maxf(ground, 0.0), at.z)   # floats on water
	return crate

func _process(delta: float) -> void:
	_streak_left = maxf(0.0, _streak_left - delta)
	for i in _popups.size():
		if not _popups[i].visible:
			continue
		_popup_age[i] += delta
		_popups[i].global_position.y += delta * 1.2
		_popups[i].modulate.a = clampf(2.0 - _popup_age[i] * 1.4, 0.0, 1.0)
		_popups[i].outline_modulate.a = _popups[i].modulate.a * 0.8
		if _popup_age[i] > 1.45:
			_popups[i].visible = false
	_hit_cue_wait -= delta
	if _hit_cross_left > 0.0:
		_hit_cross_left -= delta
		_hit_cross.visible = _hit_cross_left > 0.0
	_update_stragglers()
	if _marker_left > 0.0:
		_marker_left -= delta
		_marker_mat.albedo_color.a = clampf(_marker_left / MARKER_TIME * 1.5, 0.0, 0.9)
		_place_marker()
		if _marker_left <= 0.0:
			_marker.visible = false
