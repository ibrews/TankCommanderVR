# The "how do I drive this" card for vehicles without a start ritual: short lines on
# a dark backing, above the windscreen and facing the seat. It goes away once the
# player has both moved and fired, or after a while, so it never blocks the fight.
class_name HintBoard
extends Node3D

const DIST := 0.95           # metres ahead of the eye
const RAISE := 0.36          # and above it: clear of windscreen frames
const LINE_H := 0.053        # line pitch; capitals are about 1.6 degrees tall
const SHOW_FOR := 45.0
const LEARNT_DIST := 25.0    # driven this far...
const FADE := 1.0

var vehicle: Node3D
var _age := 0.0
var _moved := 0.0
var _last := Vector3.INF
var _shots0 := -1
var _fade := 1.0
var _label: Label3D
var _back: StandardMaterial3D

# eye: the seated eye point in `root`'s space.
static func attach(to_vehicle: Node3D, root: Node3D, eye: Vector3, text: String) -> HintBoard:
	var b := HintBoard.new()
	b.vehicle = to_vehicle
	b.position = eye + Vector3(0, RAISE, -DIST)
	b.rotation.x = atan2(RAISE, DIST)    # face the eye
	# shown by _process once somebody is in the seat: the hangar's show vehicle never
	# runs its scripts, and the card hung over it there, coaching on or off
	b.visible = false
	b._build(text)
	root.add_child(b)
	return b

func _build(text: String) -> void:
	var lines := text.split("\n")
	var longest := 0
	for l in lines:
		longest = maxi(longest, l.length())
	_label = Label3D.new()
	_label.text = text
	_label.font_size = 64
	_label.pixel_size = 0.0006
	_label.outline_size = 10
	_label.modulate = Color(1.0, 0.86, 0.5)
	_label.no_depth_test = true
	_label.render_priority = 9
	_label.outline_render_priority = 8
	_label.position.z = 0.004
	add_child(_label)
	var quad := MeshInstance3D.new()
	var qm := QuadMesh.new()
	qm.size = Vector2(longest * 0.0225 + 0.06, lines.size() * LINE_H + 0.05)
	quad.mesh = qm
	_back = StandardMaterial3D.new()
	_back.albedo_color = Color(0.04, 0.05, 0.05, 0.7)
	_back.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_back.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_back.no_depth_test = true
	_back.render_priority = 7
	quad.material_override = _back
	quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(quad)

func learnt() -> bool:
	return _moved > LEARNT_DIST and vehicle.projectiles.player_shots > _shots0

func _process(delta: float) -> void:
	# the card is for the driver's eyes: not from a chase camera or an empty seat
	var main := get_tree().get_first_node_in_group("main")
	var seated: bool = main == null or main.get("current_vehicle") == vehicle
	visible = Game.help_on and Game.ui_visible and seated and not Game.third_person and Game.alive
	if not visible:
		return
	if _shots0 < 0:
		_shots0 = vehicle.projectiles.player_shots
	_age += delta
	if _last.is_finite():
		_moved += minf(vehicle.global_position.distance_to(_last), 5.0)   # a respawn is not driving
	_last = vehicle.global_position
	# aircraft move by themselves; give everyone time to read it
	if _age > SHOW_FOR or (_age > 8.0 and learnt()):
		_fade -= delta / FADE
		_label.modulate.a = maxf(_fade, 0.0)
		_label.outline_modulate.a = maxf(_fade, 0.0)
		_back.albedo_color.a = 0.7 * maxf(_fade, 0.0)
		if _fade <= 0.0:
			queue_free()
