# A crate left by a destroyed enemy. Drive, walk or fly low over it.
class_name SupplyCrate
extends Node3D

enum Kind { REPAIR, AMMO }
const LIFETIME := 45.0
const REACH := 5.0
const REPAIR_HP := 35.0

var main: Node3D
var feedback: Node3D
var kind: int
var _age := 0.0
var _box: MeshInstance3D

func _init(main_node: Node3D, owner_feedback: Node3D, crate_kind: int) -> void:
	main = main_node
	feedback = owner_feedback
	kind = crate_kind

func _ready() -> void:
	add_to_group("supply_crates")
	var repair := kind == Kind.REPAIR
	var col := Color(0.16, 0.5, 0.2) if repair else Color(0.62, 0.42, 0.08)
	var st := MeshKit.begin()
	MeshKit.box(st, Transform3D(Basis(), Vector3.ZERO), Vector3(1.3, 1.0, 1.3), col)
	var mark := Color(0.95, 0.95, 0.9)
	if repair:   # a cross on each face
		for side in [Vector3(0, 0, 0.66), Vector3(0, 0, -0.66)]:
			MeshKit.box(st, Transform3D(Basis(), side), Vector3(0.6, 0.18, 0.03), mark)
			MeshKit.box(st, Transform3D(Basis(), side), Vector3(0.18, 0.6, 0.03), mark)
	else:        # three rounds
		for side in [0.66, -0.66]:
			for x in [-0.3, 0.0, 0.3]:
				MeshKit.box(st, Transform3D(Basis(), Vector3(x, 0, side)), Vector3(0.14, 0.55, 0.03), mark)
	_box = MeshInstance3D.new()
	_box.mesh = MeshKit.commit(st, MeshKit.mat_vcol(0.7))
	_box.position.y = 0.9
	add_child(_box)
	# a tall faint beam so it can be found from across the field
	var beam := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = 0.12
	cm.bottom_radius = 0.12
	cm.height = 14.0
	cm.radial_segments = 6
	cm.rings = 1
	beam.mesh = cm
	var bm := StandardMaterial3D.new()
	bm.albedo_color = Color(col.lightened(0.45), 0.35)
	bm.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	bm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	beam.material_override = bm
	beam.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	beam.position.y = 8.5
	add_child(beam)

func _taker() -> Node3D:
	if Game.player_mode == Game.PlayerMode.ON_FOOT:
		return main.rig.get("on_foot_body") if main.rig is XRRig else null
	return main.current_vehicle

func _process(delta: float) -> void:
	_age += delta
	_box.rotation.y += delta * 1.2
	_box.position.y = 0.9 + sin(_age * 2.5) * 0.15
	if _age > LIFETIME:
		queue_free()
		return
	var taker := _taker()
	if not Game.alive or taker == null or not is_instance_valid(taker):
		return
	var off := taker.global_position - global_position
	if Vector2(off.x, off.z).length() < REACH and absf(off.y) < 9.0:
		_collect(taker)

func _collect(taker: Node3D) -> void:
	var text := ""
	if kind == Kind.AMMO:
		var got: PackedStringArray = []
		# whichever stores this vehicle carries, up to what it started with
		for store in [["ammo", 12, 40, "SHELLS"], ["rockets_left", 4, 12, "ROCKETS"], ["bombs", 4, 12, "BOMBS"]]:
			if store[0] in taker:
				taker.set(store[0], mini(int(taker.get(store[0])) + store[1], store[2]))
				got.append("+%d %s" % [store[1], store[3]])
		text = "\n".join(got)
		if taker.has_method("_update_plaque"):
			taker.call("_update_plaque")
	if text == "":   # repair crates, and ammo for a vehicle with nothing to reload
		Game.hp = minf(Game.hp + REPAIR_HP, Game.MAX_HP)
		Game.hp_changed.emit(Game.hp)
		text = "REPAIRED"
	Sfx.play_ui("ui_select", -2.0)
	feedback.popup(text, global_position, Color(0.55, 1.0, 0.6))
	queue_free()
