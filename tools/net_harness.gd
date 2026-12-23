# One side of a two-process multiplayer check (tools/net_check.py). Runs the
# real main.tscn and takes commands over a loopback TCP socket, so the checks
# drive the same menu buttons and control APIs a player does.
#
# Wire format, one JSON object per line:
#   in:  {"id": 1, "cmd": "state"} | {"id": 2, "cmd": "eval", "expr": "..."}
#   out: {"id": 1, "value": ...}   | {"id": 2, "error": "..."}
# Expressions see: main, Game, NetManager, menu (hangar or pause board), tank.
extends Node

var _main: Node3D
var _sock := StreamPeerTCP.new()
var _buf := ""
var _world_builds := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS   # keep answering while solo is paused
	get_tree().node_added.connect(_on_node_added)
	_main = load("res://scenes/main.tscn").instantiate()
	_main.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(_main)
	var port := int(OS.get_environment("TCVR_NET_CTRL"))
	if _sock.connect_to_host("127.0.0.1", port) != OK:
		push_error("[harness] cannot reach the orchestrator")
		get_tree().quit(1)


func _on_node_added(n: Node) -> void:
	# one Terrain directly under main.world == one level build
	if _main and n is Terrain and n.get_parent() == _main.get("world"):
		_world_builds += 1


func _process(_delta: float) -> void:
	_sock.poll()
	var st := _sock.get_status()
	if st == StreamPeerTCP.STATUS_ERROR or st == StreamPeerTCP.STATUS_NONE:
		get_tree().quit(0)     # orchestrator went away
		return
	if st != StreamPeerTCP.STATUS_CONNECTED:
		return
	var n := _sock.get_available_bytes()
	if n > 0:
		_buf += _sock.get_utf8_string(n)
	while _buf.contains("\n"):
		var line := _buf.get_slice("\n", 0)
		_buf = _buf.substr(line.length() + 1)
		_handle(JSON.parse_string(line))


func _handle(msg) -> void:
	if typeof(msg) != TYPE_DICTIONARY:
		return
	var out := {"id": msg.get("id", 0)}
	match msg.get("cmd", ""):
		"state":
			out["value"] = _state()
		"eval":
			var e := Expression.new()
			var names := PackedStringArray(["main", "Game", "NetManager", "menu", "tank"])
			if e.parse(str(msg.get("expr", "")), names) != OK:
				out["error"] = e.get_error_text()
			else:
				var v = e.execute([_main, Game, NetManager, _board(), _tank()], self)
				if e.has_execute_failed():
					out["error"] = e.get_error_text()
				else:
					out["value"] = v if typeof(v) in [TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING, TYPE_ARRAY, TYPE_DICTIONARY, TYPE_NIL] else str(v)
		"quit":
			get_tree().quit(0)
			return
	_sock.put_data((JSON.stringify(out) + "\n").to_utf8_buffer())


func _board() -> Object:
	var lobby = _main.get("_pause_lobby")
	if is_instance_valid(lobby) and not lobby.is_queued_for_deletion():
		return lobby
	var m = _main.get("menu")
	return m if is_instance_valid(m) else null


func _tank() -> Object:
	var t = _main.get("current_vehicle")
	return t if is_instance_valid(t) else null


func _live(n) -> bool:
	if not is_instance_valid(n):
		return false
	var node: Node = n
	while node:                       # a freed parent does not mark its children
		if node.is_queued_for_deletion():
			return false
		node = node.get_parent()
	return true


func _state() -> Dictionary:
	var board = _board()
	var s := {
		"state": "playing" if Game.state == Game.GState.PLAYING else "menu",
		"has_menu": board != null,
		"boards": get_tree().get_nodes_in_group("menu").filter(_live).size(),
		"status": "",
		"mode": Game.mode, "level": Game.level_id, "diff": Game.difficulty, "mutator": Game.mutator,
		"hp": Game.hp, "alive": Game.alive, "score": Game.score, "wave": Game.wave,
		"hosting": NetManager.hosting, "client": NetManager.client, "has_player": NetManager.has_player(),
		"transport": NetManager._transport, "searching": NetManager.searching,
		"driver_is_host": NetManager.driver_is_host, "i_drive": NetManager.i_am_driver(),
		"peer_name": Game.peer_name, "peer_vehicle": Game.peer_vehicle, "name": Game.display_name,
		"my_kills": Game.my_kills, "their_kills": Game.their_kills,
		"round_active": Game.round_active, "round_left": Game.round_left,
		"team_mode": Game.team_mode, "paused": Game.paused,
		"driver_input": [NetManager.driver_input.x, NetManager.driver_input.y],
		"gunner_mg": NetManager.gunner_mg_held,
		"world_builds": _world_builds,
		"enemies": get_tree().get_nodes_in_group("enemies").filter(func(n): return _live(n) and not (n is NetManager.RemoteVehicle) and not (n is Npc.CabbageMan) and (n is EnemyTank or n is EnemyLight.Jeep or n is EnemyLight.Gunner or n is EnemyLight.Mortar or n is EnemyShip)).size(),
		"planes": get_tree().get_nodes_in_group("planes").filter(_live).size(),
		"replicas": NetManager.replicas._nodes.size() if _live(NetManager.replicas) else -1,
		"remote": NetManager.remote_vehicle.type if _live(NetManager.remote_vehicle) else -1,
		"crew_avatar": _live(NetManager._crew_avatar),
		"crew_shown": _live(NetManager._crew_avatar) and NetManager._crew_avatar.visible,
		"match_over": Game.match_over, "break_left": Game.match_break_left,
		"winner": Game.match_summary.get("winner", ""),
		"red": Game.team_score[Game.Team.RED], "blue": Game.team_score[Game.Team.BLUE],
		"notice": _main.hud.notice_text(), "hint": _main.hud.hint_text(), "board": _main.hud.board_text(),
		"battery": false,
		"vehicle": "",
	}
	if board and board.get("_status") != null and is_instance_valid(board._status):
		s["status"] = board._status.text
	var t = _tank()
	if t:
		s["vehicle"] = str(t.name)
		s["pos"] = [t.global_position.x, t.global_position.y, t.global_position.z]
		if t is PlayerTank:
			s["turret"] = t.turret.rotation.y
			s["ammo"] = t.ammo
			s["rockets"] = t.rockets_left
			s["loaded"] = t.loaded
			s["puppet"] = t.puppet
			s["engine"] = t.engine_on
			s["battery"] = t.battery_on
	if _live(NetManager.remote_vehicle):
		var p: Vector3 = NetManager.remote_vehicle.global_position
		s["remote_pos"] = [p.x, p.y, p.z]
	var pr = _main.get("projectiles")
	s["shots"] = pr._active.size() if _live(pr) else 0
	return s
