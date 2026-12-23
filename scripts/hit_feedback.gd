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
var _rng := RandomNumberGenerator.new()

func _init(main_node: Node3D) -> void:
	main = main_node

func _ready() -> void:
	_rng.randomize()
	Game.scored.connect(_on_scored)
	Game.player_hit.connect(_on_player_hit)
	for i in 6:
		var label := Label3D.new()
		label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		label.fixed_size = true    # readable at any range
		label.no_depth_test = true
		label.pixel_size = 0.0007
		label.font_size = 56
		label.outline_size = 14
		label.render_priority = 12
		label.outline_render_priority = 11
		label.visible = false
		add_child(label)
		_popups.append(label)
		_popup_age.append(0.0)
	_marker_mat = StandardMaterial3D.new()
	_marker_mat.albedo_color = Color(1.0, 0.18, 0.1, 0.9)
	_marker_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_marker_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_marker_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	_marker_mat.no_depth_test = true
	_marker_mat.render_priority = 15
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for p in [Vector3(0.0, 0.04, 0.0), Vector3(0.035, -0.012, 0.0), Vector3(-0.035, -0.012, 0.0)]:
		st.add_vertex(p)
	_marker = MeshInstance3D.new()
	_marker.mesh = st.commit()
	_marker.material_override = _marker_mat
	_marker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_marker.top_level = true
	_marker.visible = false
	add_child(_marker)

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
	if cam == null:
		return
	var local := cam.global_transform.affine_inverse() * _marker_source
	var bearing := atan2(local.x, -local.z)
	var offset := Vector3(sin(bearing) * MARKER_RADIUS, cos(bearing) * MARKER_RADIUS, -MARKER_DEPTH)
	_marker.global_transform = cam.global_transform * Transform3D(Basis(Vector3.BACK, -bearing), offset)

func _maybe_drop(points: int, at: Vector3) -> void:
	if Game.mode != Game.Mode.SOLO or points < CRATE_MIN_POINTS or _rng.randf() > CRATE_CHANCE:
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
	if _marker_left > 0.0:
		_marker_left -= delta
		_marker_mat.albedo_color.a = clampf(_marker_left / MARKER_TIME * 1.5, 0.0, 0.9)
		_place_marker()
		if _marker_left <= 0.0:
			_marker.visible = false
