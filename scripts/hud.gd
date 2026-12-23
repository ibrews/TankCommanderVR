# In-headset overlays for multiplayer, owned by main.gd:
#   notice      - a short line low in the view (connection news), then gone
#   power hint  - co-op gunner: the turret is dead until the driver gives power
#   match board - versus result and countdown, placed in the world ahead of the
#                 seat and carried with the vehicle (not locked to the head)
extends Node

const NOTICE_TIME := 4.0
const FADE := 0.6
const POWER_HINT := "NO TURRET POWER\nAsk your driver to flip the BATTERY switch"
const BOARD_DIST := 1.1
const BOARD_SIZE := Vector2(0.9, 0.5)

var _main: Node3D
var _notice: Label3D
var _notice_t := 0.0
var _hint: Label3D
var _board: Node3D
var _board_offset := Transform3D()     # board relative to the vehicle carrying it
var _board_vehicle: Node3D
var _title: Label3D
var _lines: Label3D
var _count: Label3D

func _init(main: Node3D) -> void:
	_main = main
	name = "Hud"
	process_mode = Node.PROCESS_MODE_ALWAYS
	process_priority = 100     # after the vehicle and rig have moved

func _ready() -> void:
	NetManager.notice.connect(notify)
	# the host announces its waves itself (EnemyManager); a co-op guest only gets the number
	Game.wave_changed.connect(func(w: int):
		if w > 0 and Game.mode == Game.Mode.COOP and NetManager.active() and not NetManager.hosting:
			notify("WAVE %d" % w))

func notify(text: String, seconds := NOTICE_TIME) -> void:
	var cam := _camera()
	if cam == null:
		return
	if not is_instance_valid(_notice):
		_notice = _head_label(cam, Vector3(0, -0.2, -0.75), Color(1.0, 0.9, 0.65))
	_notice.text = text
	_notice.visible = true
	_notice_t = seconds

func notice_text() -> String:
	return _notice.text if is_instance_valid(_notice) and _notice.visible else ""

func hint_text() -> String:
	return _hint.text if is_instance_valid(_hint) and _hint.visible else ""

func board_text() -> String:
	if not is_instance_valid(_board) or not _board.visible:
		return ""
	return "%s\n%s\n%s" % [_title.text, _lines.text, _count.text]

func _process(delta: float) -> void:
	if _notice_t > 0.0 and is_instance_valid(_notice):
		_notice_t -= delta
		var a := clampf(_notice_t / FADE, 0.0, 1.0)
		_notice.modulate.a = a
		_notice.outline_modulate.a = a
		_notice.visible = _notice_t > 0.0
	_update_power_hint()
	_update_board()

func _camera() -> Node3D:
	var rig: Node3D = _main.rig
	return rig.get("camera") if is_instance_valid(rig) else null

func _head_label(cam: Node3D, pos: Vector3, col: Color) -> Label3D:
	var l := _label(40, 0.0007, col, 30)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.width = 0.62 / l.pixel_size
	l.position = pos
	cam.add_child(l)
	return l

func _label(font: int, pixel: float, col: Color, priority: int) -> Label3D:
	var l := Label3D.new()
	l.font_size = font
	l.pixel_size = pixel
	l.modulate = col
	l.outline_size = 10
	l.no_depth_test = true
	l.render_priority = priority
	l.outline_render_priority = priority - 1
	return l

# ---------------------------------------------------------------- co-op power
func _wants_power_hint() -> bool:
	if Game.state != Game.GState.PLAYING or Game.paused or not Game.alive:
		return false
	if Game.mode != Game.Mode.COOP or not NetManager.has_player() or not NetManager.i_am_gunner():
		return false
	if NetManager.turret_powered():
		return false
	if Game.help_on:
		return true
	# coaching off: still say why, once the gunner actually tries to aim
	var t: Node3D = _main.current_vehicle
	return is_instance_valid(t) and t is PlayerTank and t.effective_turret_input().length() > 0.2

func _update_power_hint() -> void:
	var want := _wants_power_hint()
	if want and not is_instance_valid(_hint):
		var cam := _camera()
		if cam == null:
			return
		_hint = _head_label(cam, Vector3(0, -0.13, -0.75), Color(1.0, 0.75, 0.25))
		_hint.text = POWER_HINT
	if is_instance_valid(_hint):
		_hint.visible = want

# ---------------------------------------------------------------- match board
func _update_board() -> void:
	var want := Game.match_over and Game.state == Game.GState.PLAYING and Game.mode == Game.Mode.VERSUS
	if not want:
		if is_instance_valid(_board):
			_board.queue_free()
		_board = null
		return
	var vehicle: Node3D = _main.current_vehicle
	if not is_instance_valid(vehicle) or vehicle.is_queued_for_deletion():
		vehicle = null
	if not is_instance_valid(_board) or _board_vehicle != vehicle:
		_build_board(vehicle)
	if not is_instance_valid(_board):
		return
	if vehicle:
		_board.global_transform = vehicle.global_transform * _board_offset
	_board.visible = not Game.paused     # the pause board takes its place
	_fill_board()

func _build_board(vehicle: Node3D) -> void:
	var first := not is_instance_valid(_board)
	if not first:
		_board.queue_free()     # the vehicle changed under it
	_board = null
	var cam := _camera()
	if cam == null:
		return
	# the tank plays its own sting; the other vehicles have no cockpit plaque
	if first and not vehicle is PlayerTank:
		Sfx.sting("sting_over")
	_board_vehicle = vehicle
	_board = Node3D.new()
	_board.name = "MatchBoard"
	add_child(_board)
	var back := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = BOARD_SIZE
	back.mesh = quad
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.albedo_color = Color(0.05, 0.07, 0.06, 0.88)
	m.no_depth_test = true
	m.render_priority = 23
	back.material_override = m
	_board.add_child(back)
	_title = _label(96, 0.001, Color.WHITE, 26)
	_title.position = Vector3(0, 0.14, 0.005)
	_lines = _label(56, 0.001, Color(0.92, 0.94, 0.9), 26)
	_lines.position = Vector3(0, -0.01, 0.005)
	_count = _label(40, 0.001, Color(1.0, 0.75, 0.3), 26)
	_count.position = Vector3(0, -0.18, 0.005)
	for l in [_title, _lines, _count]:
		_board.add_child(l)
	var fwd := -cam.global_transform.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length() > 0.01 else Vector3.FORWARD
	# the quad's face (+Z) looks back at the player
	_board.global_transform = Transform3D(Basis(Vector3.UP, atan2(-fwd.x, -fwd.z)),
		cam.global_position + fwd * BOARD_DIST)
	if vehicle:
		_board_offset = vehicle.global_transform.affine_inverse() * _board.global_transform

func _fill_board() -> void:
	var s: Dictionary = Game.match_summary
	var winner: String = s.get("winner", "TIE")
	if s.get("team_mode", false):
		_title.text = "DRAW" if winner == "TIE" else "%s WINS" % winner
		_title.modulate = Game.team_tint(Game.Team.RED if winner == "RED" else
			(Game.Team.BLUE if winner == "BLUE" else Game.Team.NONE))
		_lines.text = "RED  %d\nBLUE  %d" % [s.get("red", 0), s.get("blue", 0)]
	else:
		_title.text = "DRAW" if winner == "TIE" else ("YOU WIN!" if winner == "YOU" else "YOU LOSE")
		_title.modulate = Color(0.45, 1.0, 0.45) if winner == "YOU" else \
			(Color(1.0, 0.45, 0.35) if winner == "THEM" else Color.WHITE)
		var me := Game.display_name if Game.display_name != "" else "You"
		var them := Game.peer_name if Game.peer_name != "" else "Opponent"
		_lines.text = "%s  %d\n%s  %d" % [me, s.get("you", 0), them, s.get("them", 0)]
	_count.text = "NEXT MATCH IN %d" % ceili(Game.match_break_left)
