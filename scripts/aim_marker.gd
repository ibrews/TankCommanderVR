# Shows where a shot fired right now would land: the tank's diamond, for the
# vehicles that never had one (jeep, boat, helicopter, planes). Follows the round's
# real arc, so it also works for the slow shells and for bombs.
class_name AimMarker
extends Node3D

const STEP := 0.16          # seconds of flight per ray
const FALLBACK := 300.0     # nothing in the way: show it this far out

var vehicle: PhysicsBody3D
var kind: int
var shot: Callable          # returns [muzzle position, velocity]
var hide_without_impact := false
var _quad: MeshInstance3D
var _target := Vector3.INF
var _tick := 0

static func attach(to_vehicle: PhysicsBody3D, shot_kind: int, muzzle: Callable, tint := Color.WHITE, bomb := false) -> AimMarker:
	var a := AimMarker.new()
	a.vehicle = to_vehicle
	a.kind = shot_kind
	a.shot = muzzle
	a.hide_without_impact = bomb
	a.top_level = true
	a._quad = MeshInstance3D.new()
	a._quad.mesh = QuadMesh.new()
	var m := StandardMaterial3D.new()
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.albedo_texture = load("res://assets/tex/reticle.png")
	m.albedo_color = tint
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	m.billboard_keep_scale = true
	m.no_depth_test = true
	m.render_priority = 10
	a._quad.material_override = m
	a._quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	a.add_child(a._quad)
	a.visible = false
	to_vehicle.add_child(a)
	return a

# Where the round would hit, or INF when it hits nothing in range.
func predict() -> Vector3:
	var s: Array = shot.call()
	var pos: Vector3 = s[0]
	var vel: Vector3 = s[1]
	var g: float = Projectiles.GRAV[kind] * Game.grav_scale()
	var space := get_world_3d().direct_space_state
	for i in ceili(Projectiles.TTL[kind] / STEP):
		vel.y -= g * STEP
		var next := pos + vel * STEP
		var res := space.intersect_ray(PhysicsRayQueryParameters3D.create(pos, next, Projectiles.PLAYER_HITS, [vehicle.get_rid()]))
		if res:
			return res.position
		pos = next
		if pos.y < -60.0:
			break
	return Vector3.INF

func _physics_process(_delta: float) -> void:
	var main := get_tree().get_first_node_in_group("main")
	if main == null or main.get("current_vehicle") != vehicle or not Game.alive or not Game.ui_visible \
			or Game.state != Game.GState.PLAYING or Game.player_mode == Game.PlayerMode.ON_FOOT:
		visible = false
		_target = Vector3.INF
		return
	_tick += 1
	if _tick % 2 == 0 and _target.is_finite():
		return    # 36 times a second is plenty
	var hit := predict()
	if not hit.is_finite():
		if hide_without_impact:
			visible = false
			_target = Vector3.INF
			return
		var s: Array = shot.call()
		hit = s[0] + (s[1] as Vector3).normalized() * FALLBACK
	_target = hit
	visible = true
	global_position = hit
	scale = Vector3.ONE * clampf(vehicle.global_position.distance_to(hit) * 0.06, 0.6, 20.0)
