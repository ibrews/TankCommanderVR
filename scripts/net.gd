# Autoload "NetManager": LAN multiplayer over ENet with UDP-broadcast
# discovery (same Wi-Fi, zero config), plus a Cloudflare WebSocket relay
# fallback for when the two headsets aren't on the same LAN.
#
# CO-OP: host simulates everything. Host station = driver + MG; client is the
# gunner (turret, cannon, breech, rockets) in a puppet tank that mirrors host
# state. Client streams gunner inputs up; host streams tank/enemy snapshots +
# shot events down. Client damage simulation is disabled.
#
# VERSUS: each peer simulates its own tank; opponents appear as a replica
# body. Shooter detects hits on the replica and RPCs damage to the victim.
#
# TWO TRANSPORTS, kept deliberately un-intertwined:
#   ENET  — Godot's own multiplayer_peer + @rpc. LAN only. _peer holds it.
#   RELAY — a WebSocketPeer talking JSON to the deployed worker's broadcast
#           relay. _relay holds it. RPCs don't exist here; every send is a
#           manual put_packet and every receive is dispatched by _relay_recv.
# _transport says which one is live. The rest of the codebase only ever calls
# host()/search()/leave() + the same s_*/c_*/v_* senders; those fan out to the
# right transport internally so callers never learn there are two.
extends Node

signal join_found(cfg: Dictionary)
# Relay-only lifecycle for the menu to surface ("reconnecting...", "lost").
signal relay_status(text: String)
# Session news a player should see even mid-mission (hud.gd).
signal notice(text: String)

const PORT := 40123
const BCAST := 40124
const SNAP_HZ := 15.0

# --- relay ---
const RELAY_URL := "wss://tank-commander.alexcoulombe.workers.dev/ws"
const RELAY_ROOM := "main"                 # always-on fallback room
const LAN_SEARCH_TIMEOUT := 4.0            # give the LAN beacon this long, then relay
const LAN_CONNECT_TIMEOUT := 8.0           # beacon heard but ENet never connects
const SESSION_WAIT := 8.0                  # online guest: the host must say what to load
const STANDBY_RETRY := 15.0                # host: how often to try the online room again
const CLOSE_ROOM_FULL := 4001              # worker.js's close code for a third player
const CLOSE_HOST_GONE := 4002              # ...and for a guest left in a hostless room
const RELAY_CONNECT_TIMEOUT := 6.0         # Godot can sit in CONNECTING for ever
const JOIN_RETRIES := 3                    # JOIN: give up sooner than a live game does
const RECONNECT_MAX := 6                   # attempts before giving up
const RECONNECT_CAP := 15.0                # backoff ceiling (s)

enum Transport { NONE, ENET, RELAY }
var _transport := Transport.NONE

var hosting := false
var client := false
var searching := false
var _peer_up := false     # host: an ENet client is fully connected right now

var _peer: ENetMultiplayerPeer
var _beacon: PacketPeerUDP
var _listen: PacketPeerUDP
var _beacon_t := 0.0
var _snap_t := 0.0

# --- relay state ---
var _relay: WebSocketPeer = null
var _relay_id := ""                        # our id from 'welcome'
var _relay_host := false                   # are WE the relay room's host?
var _relay_roster := {}                    # id -> color, for has_player()
var _search_t := 0.0                       # LAN-beacon countdown before relay
var _standby_t := 0.0                      # host: countdown before (re)joining the online room
var _awaiting_session := false             # online guest: in the room, level not yet known
var _await_t := 0.0
var _peer_kind := ""                       # snapshot kind seen while waiting (older host)
var _open_t := 0.0                         # countdown for the socket to open
var _host_for_join := false                # hosting only because JOIN found nobody
var _claimed := false                      # already asked a lone room occupant to yield
var _reconnect_at := 0.0                   # seconds until next reconnect try
var _reconnect_left := 0                   # attempts remaining
var _attempt := 0                          # failures so far, for the backoff
var _room_taken_told := false              # say it once, not on every retry
var _relay_want_open := false              # true while we intend to stay connected
var _join_cfg := {}                        # the LAN host's level, from its beacon
var _connect_t := 0.0                      # LAN guest: countdown for the ENet connect

var tank: Node3D = null              # coop tank (both sides, always PlayerTank) / my vehicle (versus, any type exposing get_aim_yaw_pitch())
var replicas: ReplicaPool = null     # client: enemy visuals
var remote_vehicle: RemoteVehicle = null  # versus: opponent replica (any vehicle type)
var _versus_world: Node3D = null     # stashed by setup_versus() for _ensure_remote_vehicle()'s lazy build
var projectiles: Projectiles = null
var fx: FxPool = null
var terrain: Terrain = null
var gunner_input := Vector2.ZERO     # host: last gunner aim from client
var gunner_mg_held := false          # host: last coax-MG button state from a client-gunner
var driver_input := Vector2.ZERO     # host: last drive stick from a client-driver (post seat-swap)

# co-op seat assignment: which peer id currently drives (the other gunners).
# Starts as the host (peer 1); flipped by the seat-swap hotkey via s_swap_seats.
var driver_is_host := true
var _host_battery := false           # guest: the host tank's battery switch
var _battery_synced := false         # guest: the value both sides last agreed on

var _round_bcast_t := 0.0            # host: throttle s_round to ~4 Hz

# Tests override these so a test host never beacons onto the real Wi-Fi, where
# a player pressing JOIN would connect to it (TCVR_LAN_ADDR=127.0.0.1).
var _port := _env_int("TCVR_PORT", PORT)
var _bcast_port := _env_int("TCVR_BCAST_PORT", BCAST)
var _lan_addr := OS.get_environment("TCVR_LAN_ADDR")

static func _env_int(name_: String, fallback: int) -> int:
	var v := OS.get_environment(name_)
	return int(v) if v.is_valid_int() else fallback

func _ready() -> void:
	# Name/team handshake — one-shot per side right after the link is up. The
	# host's half lives in _on_peer_connected (connected only while host() is
	# active, see host()/leave()); the client fires once it's fully connected
	# to the server. Both send v_hello (any_peer, reliable) so each side learns
	# the other's display name and current team assignment.
	# Connected once for the app's lifetime: per-join CONNECT_ONE_SHOT lambdas
	# survived a failed connect and fired again on the next one.
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.connection_failed.connect(func(): _lan_join_failed.call_deferred())
	multiplayer.server_disconnected.connect(func(): _end_lan_session.call_deferred(_peer))
	# also once: connecting in setup_versus() errored on every later round
	Game.game_over.connect(_on_versus_death)
	Game.game_restarted.connect(_on_game_restarted)

func _on_connected_to_server() -> void:
	if not client:
		return
	_connect_t = 0.0
	_peer_up = true      # has_player(): without this a LAN guest could not swap seats
	_send_hello()
	join_found.emit(_join_cfg)

# The beacon reached us but ENet never connected (router client isolation, or
# the host went away meanwhile): try the online room instead of sitting half
# joined with client=true.
func _lan_join_failed() -> void:
	if not (client and _transport == Transport.ENET) or _peer_up:
		return
	print("[net] LAN join failed; trying the online room")
	leave()
	_start_relay()

func _end_lan_session(lost: ENetMultiplayerPeer) -> void:
	if client and _peer == lost:
		_end_session("host left — session ended")

# A session ended that the player did not ask to end. A guest's world is only a
# mirror of the host's and cannot carry on, so it goes back to the hangar; either
# way the reason is written on the board.
func _end_session(reason: String) -> void:
	var was_guest := client
	print("[net] session ended: ", reason)
	leave()
	var m = get_tree().get_first_node_in_group("main")
	if m == null:
		return
	if was_guest and Game.state == Game.GState.PLAYING:
		Game.set_paused(false)   # takes the pause board down with it
		m.to_menu()
	if is_instance_valid(m.menu):
		m.menu.set_status(reason)
	notice.emit(reason)

func _send_hello() -> void:
	if Game.display_name == "":
		Game.display_name = Game.default_name()
	# what start_game() will actually put us in (versus has no heli/biplane/runner)
	var ride := Game.vehicle if Game.vehicle in ["tank", "jeep", "boat", "plane"] else "tank"
	# v_hello.rpc() only dispatches over the ENet transport (it needs
	# multiplayer.multiplayer_peer set); the relay has no such peer, so route
	# through the same generic typed-message channel _relay_recv()'s "hello"
	# case unpacks back into a direct v_hello(...) call.
	if _transport == Transport.RELAY:
		_relay_send({"type": "hello", "name": Game.display_name, "team": Game.my_team,
			"tmode": Game.team_mode, "vehicle": ride, "echo": false})
	elif _peer_up:
		v_hello.rpc(Game.display_name, Game.my_team, Game.team_mode, ride)

func my_id() -> int:
	return AvatarCosmetics.PlayerId.HOST if hosting else AvatarCosmetics.PlayerId.CLIENT

func their_id() -> int:
	return AvatarCosmetics.PlayerId.CLIENT if hosting else AvatarCosmetics.PlayerId.HOST

func is_client() -> bool:
	return client

func active() -> bool:
	return hosting or client

# What a guest in the driver's seat is asking for, as a stick vector. The host
# only receives a stick, so the physical tillers are converted to one (the
# inverse of PlayerTank.effective_drive()).
func _my_drive_input(t: PlayerTank) -> Vector2:
	if t.stick_drive.length() > 0.08:
		return t.stick_drive
	var l := t.tiller_l_v
	var r := t.tiller_r_v
	if absf(l) < 0.04 and absf(r) < 0.04:
		return Vector2.ZERO
	if t.gear < 0:
		l *= -0.6
		r *= -0.6
	return Vector2((l - r) * 0.5, (l + r) * 0.5)

# co-op seat helpers: which station does THIS peer currently occupy? Solo
# (not active) is always "both", so callers that gate on these still work.
func i_am_driver() -> bool:
	if not active():
		return true
	return hosting == driver_is_host

func i_am_gunner() -> bool:
	if not active():
		return true
	return hosting != driver_is_host

# "someone else is here." ENet: gate on the peer_connected signal via
# _peer_up, not just get_peers().size() -- the host used to start blasting
# authority-RPCs (s_coop_snap/s_driver_head, 15 Hz, with the enemy Array
# payload) the instant the peer count ticked up, which on-device is
# mid-ENet-handshake -- the peer's channel isn't ready and the host would
# push into a half-open connection ("multiplayer peer which is not
# connected"). _peer_up only flips true once ENet confirms the link. RELAY:
# the room roster has anyone besides us. Both gate the same snapshot-send
# logic in _process().
func has_player() -> bool:
	if _transport == Transport.RELAY:
		return _relay_roster.size() > 0
	return _peer_up

func leave() -> void:
	_close_lan_host()
	_close_relay()
	_awaiting_session = false
	_peer_kind = ""
	_host_for_join = false
	_claimed = false
	_room_taken_told = false
	_join_cfg = {}
	_connect_t = 0.0
	_transport = Transport.NONE
	hosting = false
	client = false
	searching = false
	_snap_seen = false
	if _listen:
		_listen.close()
		_listen = null
	tank = null
	replicas = null
	if remote_vehicle:
		remote_vehicle.queue_free()
	remote_vehicle = null
	_versus_world = null
	driver_is_host = true
	# Input + avatar state must not leak into the NEXT session (2026-07-16 MP
	# audit): gunner/driver inputs only otherwise reset in _on_peer_connected,
	# which the relay path never runs — a fresh relay coop session started
	# with the previous one's last aim/MG-held/drive vector. And _crew_avatar
	# is freed WITH the tank when main tears the world down, but a freed node
	# is not `== null`, so _ensure_crew_avatar()'s null-guard never rebuilt it
	# — the peer's crew body silently never spawned again.
	gunner_input = Vector2.ZERO
	gunner_mg_held = false
	driver_input = Vector2.ZERO
	if is_instance_valid(_crew_avatar):
		_crew_avatar.queue_free()
	_crew_avatar = null
	Game.round_active = false
	Game.clear_match()
	Game.peer_name = ""
	Game.peer_vehicle = ""
	Game.team_mode = false
	Game.my_team = Game.Team.NONE
	_name_billboards.clear()

# A host is reachable two ways at once: it listens and beacons on the local
# network for as long as it has no guest, and after a few seconds also parks a
# second socket in the online room. Whichever guest arrives first takes the
# seat and the other path closes. (The old hand-over shut the LAN server after
# 4 s, so a friend on the same Wi-Fi who pressed JOIN later could not find it.)
func host() -> void:
	leave()
	hosting = true
	_standby_t = LAN_SEARCH_TIMEOUT
	_open_lan_host()

func _open_lan_host() -> void:
	_transport = Transport.ENET
	_peer = ENetMultiplayerPeer.new()
	if _lan_addr != "":
		_peer.set_bind_ip(_lan_addr)
	if _peer.create_server(_port, 1) != OK:
		push_warning("[net] cannot listen on :%d; online only" % _port)
		_peer = null
		_standby_t = 0.0
		return
	multiplayer.multiplayer_peer = _peer
	# Own the connect/disconnect edges instead of polling get_peers() in
	# _process: the host must NOT emit any snapshot until ENet says the peer
	# is really up, and must stop the instant it drops (an .rpc() into a
	# torn-down peer is the "not connected" spam and, on-device, the join-time
	# crash). One_shot-free connect so a client can rejoin after leaving.
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	_beacon = PacketPeerUDP.new()
	_beacon.set_broadcast_enabled(true)
	_beacon.set_dest_address(_lan_addr if _lan_addr != "" else "255.255.255.255", _bcast_port)
	print("[net] hosting on :%d, beaconing" % _port)

func _close_lan_host() -> void:
	if multiplayer.peer_connected.is_connected(_on_peer_connected):
		multiplayer.peer_connected.disconnect(_on_peer_connected)
	if multiplayer.peer_disconnected.is_connected(_on_peer_disconnected):
		multiplayer.peer_disconnected.disconnect(_on_peer_disconnected)
	if _peer:
		_peer.close()
		_peer = null
	multiplayer.multiplayer_peer = null
	_peer_up = false
	if _beacon:
		_beacon.close()
		_beacon = null

func _close_relay() -> void:
	_relay_want_open = false
	if _relay:
		_relay.close()
		_relay = null
	_relay_id = ""
	_relay_host = false
	_relay_roster.clear()
	_reconnect_left = 0

func _on_peer_connected(id: int) -> void:
	_peer_up = true
	_close_relay()     # a Wi-Fi guest has the seat: leave the online room
	print("[net] peer %d connected" % id)
	_on_guest_joined()

func _on_peer_disconnected(id: int) -> void:
	_peer_up = false
	print("[net] peer %d disconnected" % id)
	_drop_guest()
	_standby_t = LAN_SEARCH_TIMEOUT

# Seats and crew inputs back to default. Both sides do this whenever the pairing
# changes, or they can end up holding opposite beliefs about who drives.
func _reset_crew() -> void:
	_snap_seen = false
	gunner_input = Vector2.ZERO
	gunner_mg_held = false
	driver_input = Vector2.ZERO
	driver_is_host = true
	_apply_seat_roles()

# Host: somebody just took the second seat (either transport).
func _on_guest_joined() -> void:
	_reset_crew()
	# The round clock and score belong to the pairing. It was running (or had
	# already expired, ending the round on arrival) while the host waited alone.
	if Game.state == Game.GState.PLAYING:
		_begin_match()
	_send_hello()
	if _transport == Transport.RELAY:
		# the beacon tells a Wi-Fi guest what to load; this is how an online one learns
		_relay_send({"type": "evt", "e": "s_session", "mode": Game.mode, "level": Game.level_id,
			"diff": Game.difficulty, "mut": Game.mutator, "join": true, "echo": false})

# Host: the guest is gone. Don't let the ghost keep the driver seat, a latched
# stick, a crew body or a target standing in the arena.
func _drop_guest() -> void:
	_reset_crew()
	if Game.peer_name != "":
		notice.emit("%s left" % Game.peer_name)
	if is_instance_valid(_crew_avatar):
		_crew_avatar.queue_free()
	_crew_avatar = null
	if is_instance_valid(remote_vehicle):
		remote_vehicle.queue_free()
	remote_vehicle = null
	Game.peer_name = ""
	Game.peer_vehicle = ""
	_refresh_name_billboards()
	# a result board for an opponent who is gone would count down to nobody
	if Game.match_over:
		Game.start_round(Game.round_len)

# ----------------------------------------------- host: parked in the online room
func _standby_process(delta: float) -> void:
	if _relay == null:
		if _peer_up:
			return
		_standby_t -= delta
		if _standby_t <= 0.0:
			_standby_t = STANDBY_RETRY
			_relay_open()
		return
	_relay.poll()
	_relay_pump()
	if _relay and (_relay.get_ready_state() == WebSocketPeer.STATE_CLOSED or _open_timed_out(delta)):
		_close_relay()     # includes 'room full': two others are playing there

func _standby_recv(env: Dictionary) -> void:
	match env.get("type", ""):
		"welcome":
			if bool(env.get("host", false)):
				_room_taken_told = false
				_relay_id = str(env.get("id", ""))
				_relay_host = true
				print("[net] also waiting in the online room")
			else:
				# Somebody else's game is in there. Never turn a running host
				# into their guest (that threw the player out of their level).
				print("[net] online room already hosted; staying on Wi-Fi")
				if not _room_taken_told:
					_room_taken_told = true
					relay_status.emit("online room is taken — same-Wi-Fi friends can still join")
				# Someone alone in there may only have pressed JOIN and be
				# waiting for us: ask once, and look again shortly if they move.
				if not _claimed and env.get("roster", []).size() == 1:
					_claimed = true
					_standby_t = 3.0
					_relay_send({"type": "host_claim", "echo": false})
				_close_relay()
		"host_claim":
			# They chose HOST; we only wanted to JOIN, so go and join them.
			if _host_for_join and not has_player():
				print("[net] another player is hosting; joining them")
				search()
		"full":
			_close_relay()
		"hello":
			# only a real guest says hello; a bare 'join' can be another host
			# checking whether the room is free
			_close_lan_host()
			_transport = Transport.RELAY
			_relay_want_open = true
			_reconnect_left = RECONNECT_MAX
			_relay_roster = {str(env.get("byId", "")): env.get("byColor", 0)}
			_on_guest_joined()
			_relay_hello(env)

func _relay_hello(env: Dictionary) -> void:
	if str(env.get("byId", "")) == _relay_id:
		return     # the worker echoes to the sender by default
	v_hello(str(env.get("name", "")), int(env.get("team", 0)),
		bool(env.get("tmode", false)), str(env.get("vehicle", "tank")))

func search() -> void:
	leave()
	_listen = PacketPeerUDP.new()
	_listen.bind(_bcast_port, _lan_addr if _lan_addr != "" else "*")
	searching = true
	_search_t = LAN_SEARCH_TIMEOUT     # ...then fall through to the relay
	print("[net] searching for host beacon (relay fallback in %ds)..." % int(LAN_SEARCH_TIMEOUT))

# =============================================================== RELAY FALLBACK
# Reached when search()'s LAN beacon-listen window elapses with no host found.
# We join the shared room; the worker's 'welcome' tells us if we're host.
func _start_relay() -> void:
	# tear the LAN listen down but keep the join_found contract alive
	if _listen:
		_listen.close()
		_listen = null
	searching = false
	_transport = Transport.RELAY
	_relay_want_open = true
	_reconnect_left = JOIN_RETRIES
	_attempt = 0
	relay_status.emit("connecting to online room...")
	_relay_open()

func _relay_open() -> void:
	_relay = WebSocketPeer.new()
	_open_t = RELAY_CONNECT_TIMEOUT
	# Tests set TCVR_RELAY_URL so they never join the live room players use.
	var base := OS.get_environment("TCVR_RELAY_URL")
	var url := "%s/%s" % [base if base != "" else RELAY_URL, RELAY_ROOM]
	var err := _relay.connect_to_url(url)
	if err != OK:
		push_warning("[net] relay connect_to_url failed: %s" % err)
		_relay_schedule_reconnect()
		return
	print("[net] relay connecting to ", url)

# Exponential backoff: 1,2,4,8,15,15... capped, give up after RECONNECT_MAX.
func _relay_schedule_reconnect() -> void:
	if not _relay_want_open:
		return
	if _reconnect_left <= 0:
		_end_session("connection lost — couldn't reach the online room")
		return
	_reconnect_at = minf(RECONNECT_CAP, pow(2.0, _attempt))
	_attempt += 1
	_reconnect_left -= 1
	_relay = null
	relay_status.emit("reconnecting in %ds..." % int(ceil(_reconnect_at)))
	print("[net] relay reconnect in %.0fs (%d left)" % [_reconnect_at, _reconnect_left])

func _relay_send(msg: Dictionary) -> void:
	if _relay == null or _relay.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	_relay.put_packet(JSON.stringify(msg).to_utf8_buffer())

func _process(delta: float) -> void:
	# host beacon (until someone joins), plus the parked online socket
	if hosting and _transport == Transport.ENET:
		if _beacon and not has_player():
			_beacon_t -= delta
			if _beacon_t <= 0.0:
				_beacon_t = 1.0
				var msg := "TCVR|%d|%s|%d|%s" % [Game.mode, Game.level_id, Game.difficulty, Game.mutator]
				_beacon.put_packet(msg.to_utf8_buffer())
		_standby_process(delta)
	if _connect_t > 0.0:
		_connect_t -= delta
		if _connect_t <= 0.0:
			_lan_join_failed()
	# join search
	if searching and _listen and _listen.get_available_packet_count() > 0:
		var pkt := _listen.get_packet().get_string_from_utf8()
		var ip := _listen.get_packet_ip()
		var parts := pkt.split("|")
		if parts[0] == "TCVR" and parts.size() >= 4:
			searching = false
			_listen.close()
			_listen = null
			_peer = ENetMultiplayerPeer.new()
			if _peer.create_client(ip, _port) != OK:
				_peer = null
				_start_relay()
			else:
				multiplayer.multiplayer_peer = _peer
				_transport = Transport.ENET
				client = true
				_join_cfg = {"mode": int(parts[1]), "level": parts[2], "diff": int(parts[3]),
					"mutator": parts[4] if parts.size() > 4 else ""}
				_connect_t = LAN_CONNECT_TIMEOUT
				print("[net] joining host at ", ip)
	# no LAN host within the window -> fall through to the online relay room
	if searching:
		_search_t -= delta
		if _search_t <= 0.0:
			print("[net] no LAN host; falling back to relay room '%s'" % RELAY_ROOM)
			_start_relay()
	_match_tick(delta)
	_unblock_view()
	if client and Game.mode == Game.Mode.COOP and Game.state == Game.GState.PLAYING and has_player():
		_send_battery()
	# relay pump: reconnect countdown + poll + snapshots handled below
	if _transport == Transport.RELAY:
		_relay_process(delta)
		return
	# snapshots (ENet)
	if Game.state != Game.GState.PLAYING or not active():
		return
	_snap_t -= delta
	if _snap_t <= 0.0:
		_snap_t = 1.0 / SNAP_HZ
		if hosting and has_player():
			if Game.mode == Game.Mode.COOP and _coop_tank():
				_send_coop_snap()
			elif Game.mode == Game.Mode.VERSUS and tank:
				var aim: Vector2 = tank.get_aim_yaw_pitch()
				s_versus_state.rpc(tank.global_transform, aim.x, aim.y,
					_my_head_rel(), _my_hand_rel(true), _my_hand_rel(false), _my_move_flags())
		elif client and tank and has_player():
			if Game.mode == Game.Mode.COOP and _coop_tank():
				var co_tank := _coop_tank()
				# stream whichever station this client currently holds; the host
				# routes it to the turret (gunner) or the tracks (driver)
				if i_am_driver():
					c_driver.rpc_id(1, _my_drive_input(co_tank), _my_head_rel(),
						_my_hand_rel(true), _my_hand_rel(false), _my_move_flags())
				else:
					c_gunner.rpc_id(1, co_tank.effective_turret_input(), _my_head_rel(),
						_my_hand_rel(true), _my_hand_rel(false), _my_move_flags(), co_tank.mg_held)
			elif Game.mode == Game.Mode.VERSUS:
				var aim: Vector2 = tank.get_aim_yaw_pitch()
				s_versus_state.rpc(tank.global_transform, aim.x, aim.y,
					_my_head_rel(), _my_hand_rel(true), _my_hand_rel(false), _my_move_flags())

# --------------------------------------------------------------- relay per-frame
func _relay_process(delta: float) -> void:
	# waiting on a scheduled reconnect
	if _relay == null:
		if not _relay_want_open:
			return
		_reconnect_at -= delta
		if _reconnect_at <= 0.0:
			_relay_open()
		return
	if _awaiting_session:
		_await_t -= delta
		if _await_t <= 0.0:
			_session_wait_over()
			return
	_relay.poll()
	_relay_pump()
	if _relay == null:
		return
	var st := _relay.get_ready_state()
	if st == WebSocketPeer.STATE_CLOSED or _open_timed_out(delta):
		# The worker sends 'full' and closes in one go, and Godot drops unread
		# packets on close, so the close code is what actually reaches us.
		if _relay.get_close_code() == CLOSE_ROOM_FULL:
			_on_room_full()
			return
		if client and _relay.get_close_code() == CLOSE_HOST_GONE:
			_end_session("host left — session ended")
			return
		if hosting:
			# Our own link dropped; the worker tells the guest 'host_left'. Keep
			# playing, listen on Wi-Fi again and go back to the online room.
			print("[net] relay link lost; still hosting")
			_close_relay()
			_drop_guest()
			notice.emit("online link lost — reconnecting")   # outranks "left"
			_standby_t = 1.0
			_open_lan_host()
			return
		# unexpected drop while we still want to be connected -> backoff retry
		if _relay_want_open:
			_relay_roster.clear()
			push_warning("[net] relay closed (code %d); reconnecting" % _relay.get_close_code())
			_relay_schedule_reconnect()
		return
	# STATE_CONNECTING / STATE_CLOSING: just keep polling next frame
	# snapshots over the relay (only once OPEN and playing)
	if st != WebSocketPeer.STATE_OPEN or Game.state != Game.GState.PLAYING or not active():
		return
	_snap_t -= delta
	if _snap_t <= 0.0:
		_snap_t = 1.0 / SNAP_HZ
		_relay_send_snapshot()

# ------------------------------------------------------------- relay: receive
# a handled message may end the session ('full', 'host_left') and drop _relay
# mid-loop, so re-check it every packet
func _relay_pump() -> void:
	while _relay != null and _relay.get_available_packet_count() > 0:
		_relay_recv(_relay.get_packet())

# The worker hands us: welcome/join/leave (roster), verbatim 'state' from other
# peers, and byId/byColor/byHost-stamped one-off typed messages. We map those
# back onto the same s_*/c_*/v_* handlers the ENet path already uses.
func _relay_recv(bytes: PackedByteArray) -> void:
	var env = JSON.parse_string(bytes.get_string_from_utf8())
	if typeof(env) != TYPE_DICTIONARY:
		return
	if _transport == Transport.ENET:
		_standby_recv(env)
		return
	match env.get("type", ""):
		"welcome":
			var room_host := bool(env.get("host", false))
			if room_host and client:
				# We were a guest and the room is now empty: the host is gone.
				# (The worker never re-promotes, so nobody would be simulating.)
				_end_session("host left — session ended")
				return
			_relay_id = str(env.get("id", ""))
			_relay_host = room_host
			_relay_roster.clear()
			for r in env.get("roster", []):
				var rid := str(r.get("id", ""))
				if rid != _relay_id:
					_relay_roster[rid] = r.get("color", "")
			# reconnect succeeded: refresh the budget for next time
			if _attempt > 0 and Game.state == Game.GState.PLAYING:
				notice.emit("reconnected")
			_reconnect_left = RECONNECT_MAX
			_attempt = 0
			print("[net] relay welcome id=%s host=%s roster=%d" % [_relay_id, _relay_host, _relay_roster.size()])
			if room_host:
				_become_host()
				return
			if client:
				_reset_crew()   # the host reset its seats when we dropped
				Game.clear_match()   # ...and its match
			else:
				client = true
				_awaiting_session = true
				_await_t = SESSION_WAIT
				relay_status.emit("found the online room, waiting for the host...")
			# Declare ourselves (name/team/vehicle) on every (re)connect -- the
			# ENet path gets this for free via connected_to_server/peer_connected
			# signals, but the relay's "welcome" is the only equivalent moment.
			# It is also what tells the host a guest has really arrived.
			_send_hello()
		"join":
			var jid := str(env.get("id", ""))
			if jid != _relay_id:
				_relay_roster[jid] = env.get("color", "")
		"leave":
			if _relay_roster.erase(str(env.get("id", ""))) and hosting and _relay_roster.is_empty():
				# keep this socket parked in the room and listen on Wi-Fi again
				_drop_guest()
				_relay_want_open = false
				_open_lan_host()
		"full":
			_on_room_full()
		"host_left":
			# Sim authority is gone; no safe mid-session re-election (see the
			# welcome guard above). End cleanly.
			if client:
				_end_session("host left — session ended")
		"hello":
			_relay_hello(env)
		"state":
			var s = env.get("s", {})
			if typeof(s) != TYPE_DICTIONARY:
				return
			if _awaiting_session:
				_peer_kind = str(s.get("k", ""))
			else:
				_relay_apply_state(s)
		# one-off typed messages (stamped byId/byColor/byHost by the worker)
		"evt":
			_relay_apply_evt(env)
		_:
			pass

func _open_timed_out(delta: float) -> bool:
	if _relay.get_ready_state() != WebSocketPeer.STATE_CONNECTING:
		return false
	_open_t -= delta
	return _open_t <= 0.0

# Worker capped the room at 2 (see worker.js). A reconnecting guest may just be
# seeing its own dead socket, so it keeps trying; anyone else gives up.
func _on_room_full() -> void:
	if client and not _awaiting_session and _reconnect_left > 0:
		_relay_schedule_reconnect()
	else:
		_end_session("online room is full — try again later")

# JOIN found the online room empty: we host. Listen on Wi-Fi as well, so the
# next player can reach us either way.
func _become_host() -> void:
	hosting = true
	_host_for_join = true
	_relay_want_open = false
	_reconnect_left = 0
	if Game.mode != Game.Mode.VERSUS:
		Game.mode = Game.Mode.COOP
	_open_lan_host()
	join_found.emit({"mode": Game.mode, "level": Game.level_id, "diff": Game.difficulty,
		"mutator": Game.mutator})

func _enter_session(cfg: Dictionary) -> void:
	_awaiting_session = false
	join_found.emit(cfg)

func _session_wait_over() -> void:
	if _peer_kind == "coop" or _peer_kind == "versus":
		# a host on an older build streams its game but never says what to load
		_enter_session({"mode": Game.Mode.COOP if _peer_kind == "coop" else Game.Mode.VERSUS,
			"level": Game.level_id, "diff": Game.difficulty, "mutator": Game.mutator})
	else:
		_end_session("nobody is hosting in the online room — try again")

# high-frequency snapshot, shaped per role/mode, sent as {type:'state', s:{...}}
func _relay_send_snapshot() -> void:
	if hosting and has_player():
		if Game.mode == Game.Mode.COOP and _coop_tank():
			_relay_send({"type": "state", "s": _coop_snap_dict()})
		elif Game.mode == Game.Mode.VERSUS and tank:
			_relay_send({"type": "state", "s": _versus_state_dict()})
	elif client and tank:
		if Game.mode == Game.Mode.COOP and _coop_tank():
			# Branch on the CURRENT seat exactly like the ENet path in _process()
			# does -- this used to be hardcoded to the gunner shape, which left a
			# relay client-driver with NO channel for its drive stick at all
			# (post-swap the tank was simply undrivable; 2026-07-16 MP audit).
			var co_tank := _coop_tank()
			if i_am_driver():
				_relay_send({"type": "state", "s": {
					"k": "driver",
					"in": _v2(_my_drive_input(co_tank)),
					"head": _t3(_my_head_rel()),
					"hl": _t3(_my_hand_rel(true)),
					"hr": _t3(_my_hand_rel(false)),
					"mf": _my_move_flags(),
				}})
			else:
				_relay_send({"type": "state", "s": {
					"k": "gunner",
					"in": _v2(co_tank.effective_turret_input()),
					"head": _t3(_my_head_rel()),
					"hl": _t3(_my_hand_rel(true)),
					"hr": _t3(_my_hand_rel(false)),
					"mf": _my_move_flags(),
					"mg": co_tank.mg_held,
				}})
		elif Game.mode == Game.Mode.VERSUS:
			_relay_send({"type": "state", "s": _versus_state_dict()})

func _coop_snap_dict() -> Dictionary:
	# co-op is invariantly tank-only -- see the matching cast note in _process().
	var co_tank: PlayerTank = tank
	var enemies: Array = []
	for e in _enemy_list():
		enemies.append([e[0], e[1], _t3(e[2]), e[3]])
	return {
		"k": "coop",
		"t": _t3(co_tank.global_transform), "ty": co_tank.turret.rotation.y, "ge": co_tank.gun_elev,
		"hp": Game.hp, "ammo": co_tank.ammo, "rk": co_tank.rockets_left, "ld": co_tank.loaded,
		"eng": co_tank.engine_on, "wave": Game.wave, "score": Game.score, "en": enemies,
		"head": _t3(_my_head_rel()), "hl": _t3(_my_hand_rel(true)), "hr": _t3(_my_hand_rel(false)),
		"mf": _my_move_flags(), "bat": co_tank.battery_on,
	}

func _versus_state_dict() -> Dictionary:
	var aim: Vector2 = tank.get_aim_yaw_pitch()
	return {
		"k": "versus",
		"t": _t3(tank.global_transform), "ty": aim.x, "ge": aim.y,
		"head": _t3(_my_head_rel()), "hl": _t3(_my_hand_rel(true)), "hr": _t3(_my_hand_rel(false)),
		"mf": _my_move_flags(),
	}

# apply an incoming state dict from the other peer (reuses ENet-path handlers)
func _relay_apply_state(s: Dictionary) -> void:
	match s.get("k", ""):
		"coop":
			var enemies: Array = []
			for e in s.get("en", []):
				enemies.append([int(e[0]), int(e[1]), _un_t3(e[2]), float(e[3])])
			s_coop_snap(_un_t3(s["t"]), s["ty"], s["ge"], s["hp"], int(s["ammo"]),
				int(s["rk"]), s["ld"], s["eng"], int(s["wave"]), int(s["score"]), enemies,
				bool(s.get("bat", true)))
			s_driver_head(_un_t3(s["head"]), _un_t3(s["hl"]), _un_t3(s["hr"]), int(s["mf"]))
		"gunner":
			c_gunner(_un_v2(s["in"]), _un_t3(s["head"]), _un_t3(s["hl"]), _un_t3(s["hr"]),
				int(s["mf"]), s.get("mg", false))
		"driver":
			c_driver(_un_v2(s["in"]), _un_t3(s["head"]), _un_t3(s["hl"]), _un_t3(s["hr"]),
				int(s["mf"]))
		"versus":
			s_versus_state(_un_t3(s["t"]), s["ty"], s["ge"], _un_t3(s["head"]),
				_un_t3(s["hl"]), _un_t3(s["hr"]), int(s["mf"]))

# apply a one-off typed event {type:'evt', e:<name>, ...}
func _relay_apply_evt(env: Dictionary) -> void:
	var e := str(env.get("e", ""))
	# s_* messages come from the host; a host never takes orders from them
	if hosting and e.begins_with("s_"):
		return
	if _awaiting_session and e != "s_session":
		return
	match e:
		"c_event": c_event(env.get("kind", ""))
		"s_shot":
			s_shot(int(env["kind"]), _un_v3(env["pos"]), _un_v3(env["vel"]))
		"v_i_died": v_i_died()
		"v_shot":
			v_shot(int(env["kind"]), _un_v3(env["pos"]), _un_v3(env["vel"]))
		"v_damage": v_damage(float(env.get("amount", 0.0)))
		"s_round":
			s_round(float(env.get("left", 0.0)), bool(env.get("active", false)),
				bool(env.get("tmode", false)), int(env.get("red", 0)), int(env.get("blue", 0)))
		"s_score":
			s_score(int(env.get("hk", 0)), int(env.get("gk", 0)), int(env.get("red", 0)),
				int(env.get("blue", 0)))
		"s_match_over":
			s_match_over(int(env.get("hk", 0)), int(env.get("gk", 0)), int(env.get("red", 0)),
				int(env.get("blue", 0)), float(env.get("brk", 0.0)))
		"s_match_start":
			s_match_start()
		# host god-mode + seat-swap — relay counterparts of the authority RPCs
		# (2026-07-16 MP audit: these five had no relay path at either end)
		"s_session":
			var cfg := {"mode": int(env.get("mode", Game.mode)), "level": str(env.get("level", Game.level_id)),
				"diff": int(env.get("diff", Game.difficulty)), "mutator": str(env.get("mut", ""))}
			if _awaiting_session:
				_enter_session(cfg)
			elif not (env.get("join", false) and cfg.mode == Game.mode and cfg.level == Game.level_id
					and cfg.diff == Game.difficulty and cfg.mutator == Game.mutator):
				# (a reconnect re-sends the level we are already in)
				s_session(cfg.mode, cfg.level, cfg.diff, cfg.mutator)
		"s_add_bots":
			s_add_bots(int(env.get("count", 0)))
		"s_boss":
			z_boss_state(_un_v3(env["pos"]), float(env.get("yaw", 0.0)), bool(env.get("dead", false)))
		"s_team_mode":
			s_team_mode(bool(env.get("on", false)))
		"c_swap_seats":
			c_swap_seats()
		"s_seats":
			s_seats(bool(env.get("hd", true)))

# ---- level boss (co-op): the host's copy is the real one.
func send_boss_state(pos: Vector3, yaw: float, dead: bool) -> void:
	if not hosting or not has_player():
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_boss", "pos": _v3(pos), "yaw": yaw, "dead": dead, "echo": false})
	else:
		z_boss_state.rpc(pos, yaw, dead)

# Named to sort last among the RPCs: Godot numbers them alphabetically, so any
# earlier name would renumber the others and break mixed-version LAN games.
@rpc("authority", "reliable")
func z_boss_state(pos: Vector3, yaw: float, dead: bool) -> void:
	if _awaiting_session:
		return
	get_tree().call_group("level_boss", "host_state", pos, yaw, dead)

# ---- (de)serialization helpers: JSON only carries floats/arrays, so pack
# Transform3D/Vector2/Vector3 into plain number arrays and back.
func _t3(t: Transform3D) -> Array:
	var b := t.basis
	var o := t.origin
	return [b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z, o.x, o.y, o.z]

func _un_t3(a) -> Transform3D:
	if typeof(a) != TYPE_ARRAY or a.size() < 12:
		return Transform3D()
	return Transform3D(
		Basis(Vector3(a[0], a[1], a[2]), Vector3(a[3], a[4], a[5]), Vector3(a[6], a[7], a[8])),
		Vector3(a[9], a[10], a[11]))

func _v2(v: Vector2) -> Array: return [v.x, v.y]
func _un_v2(a) -> Vector2: return Vector2(a[0], a[1]) if typeof(a) == TYPE_ARRAY else Vector2.ZERO
func _v3(v: Vector3) -> Array: return [v.x, v.y, v.z]
func _un_v3(a) -> Vector3: return Vector3(a[0], a[1], a[2]) if typeof(a) == TYPE_ARRAY else Vector3.ZERO

# ================================================================ CO-OP
# Driving/engine controls that belong to whoever holds the DRIVER seat.
const _DRIVE_CONTROLS := ["tiller_l", "tiller_r", "gear", "battery", "starter", "lights", "fuel_pump", "horn"]

# `tank` also holds versus vehicles (jeep/boat/plane), and between a session
# change and the deferred rebuild Game.mode can already say COOP while the old
# vehicle is still here -- so never cast it blind.
func _coop_tank() -> PlayerTank:
	if is_instance_valid(tank) and tank is PlayerTank:
		return tank as PlayerTank
	return null

func setup_coop(t: PlayerTank) -> void:
	tank = t
	if client:
		t.puppet = true
		_host_battery = false      # a fresh mirror tank starts switched off
		_battery_synced = false
		if t.projectiles:
			t.projectiles.damage_enabled = false
	# a guest rebuilding its own copy (vehicle, time of day) keeps its seat
	if hosting:
		driver_is_host = true
	_apply_seat_roles()
	# co-op wave-survival framing: host arms a round clock both sides display
	# (coop stays wave-based; the timer is just an optional shared countdown)
	if hosting:
		Game.start_round(Game.round_len)
		_broadcast_round(Game.round_left, true, Game.team_mode, 0, 0)
	_spawn_name_billboard(t, their_id())

# Enable/disable this peer's cockpit controls for its CURRENT seat. Split out
# of setup_coop() so the seat-swap hotkey (s_swap_seats) can re-apply it live.
# "am I the driver?" = (I'm host) == (driver is host).
func _apply_seat_roles() -> void:
	var co_tank := _coop_tank()
	if co_tank == null:
		return
	var c: Dictionary = co_tank.cockpit["controls"]
	var i_drive := hosting == driver_is_host
	# driver owns the tillers/engine; gunner owns the turret grip
	for k in _DRIVE_CONTROLS:
		if c.has(k):
			c[k].enabled = i_drive
	if c.has("grip"):
		c["grip"].enabled = not i_drive

# The turret only moves with the host tank's battery on.
func turret_powered() -> bool:
	var co_tank := _coop_tank()
	if co_tank == null or (client and not _snap_seen):
		return true
	return co_tank.battery_on if hosting else _host_battery

# Guest: mirror the host's battery switch; while I hold the driver seat, my own
# flips go to the host (my switch only moved my copy of the tank).
func _mirror_battery(co_tank: PlayerTank, on: bool) -> void:
	var host_flipped := on != _host_battery
	_host_battery = on
	if host_flipped or not i_am_driver():
		_battery_synced = on
		if co_tank.battery_on != on:
			co_tank.cockpit["controls"]["battery"].flip()

func _send_battery() -> void:
	var co_tank := _coop_tank()
	if co_tank and i_am_driver() and co_tank.battery_on != _battery_synced:
		_battery_synced = co_tank.battery_on
		send_client_event("battery_on" if _battery_synced else "battery_off")

func make_replica_pool(t: Terrain) -> ReplicaPool:
	replicas = ReplicaPool.new()
	terrain = t
	return replicas

func _send_coop_snap() -> void:
	# co-op is invariantly tank-only -- see the matching cast note in _process().
	var co_tank: PlayerTank = tank
	var head := _my_head_rel()
	if head != Transform3D():
		s_driver_head.rpc(head, _my_hand_rel(true), _my_hand_rel(false), _my_move_flags())
	s_coop_snap.rpc(co_tank.global_transform, co_tank.turret.rotation.y, co_tank.gun_elev,
		Game.hp, co_tank.ammo, co_tank.rockets_left, co_tank.loaded, co_tank.engine_on, Game.wave, Game.score, _enemy_list(),
		co_tank.battery_on)

# [type, id, transform, turret yaw] per live AI unit. Only units the replica
# pool can draw: the NPCs share the "enemies" group and used to reach the guest
# as enemy tanks, and so did warships.
const COMMANDER_TURN := TAU * 2.0
func _enemy_list() -> Array:
	var out: Array = []
	for grp in ["enemies", "planes"]:
		for n in get_tree().get_nodes_in_group(grp):
			var type := -1
			var aux := 0.0
			if n is EnemyTank:
				type = 0
				# a whole turn extra marks the commander; an older guest just sees the same angle
				aux = wrapf(n.turret.rotation.y, -PI, PI) + (COMMANDER_TURN if n.commander else 0.0)
			elif n is EnemyPlane:
				type = 1
			elif n is EnemyLight.Jeep:
				type = 2
			elif n is EnemyLight.Gunner:
				type = 3
			elif n is EnemyLight.Mortar:
				type = 4
			elif n is EnemyShip:
				type = 5
			if type >= 0 and _live(n):
				out.append([type, n.get_instance_id(), n.global_transform, aux])
	return out

@rpc("any_peer", "unreliable_ordered")
func c_gunner(input: Vector2, head_rel := Transform3D(), hand_l_rel := Transform3D(),
		hand_r_rel := Transform3D(), move_flags := 0, mg_held := false) -> void:
	gunner_input = input
	gunner_mg_held = mg_held
	if head_rel != Transform3D():
		_apply_crew_avatar(head_rel, hand_l_rel, hand_r_rel, move_flags)

# Seat-swapped coop: a client that now holds the DRIVER seat streams its drive
# stick here; PlayerTank._update_drive() consumes driver_input on the host.
@rpc("any_peer", "unreliable_ordered")
func c_driver(drive: Vector2, head_rel := Transform3D(), hand_l_rel := Transform3D(),
		hand_r_rel := Transform3D(), move_flags := 0) -> void:
	driver_input = drive
	# the guest's own starter switch only reaches its mirror tank
	var co_tank := _coop_tank()
	if hosting and co_tank and drive.length() > 0.5 and not co_tank.engine_on \
			and not co_tank.starting and Game.alive:
		co_tank.quick_start()
	if head_rel != Transform3D():
		_apply_crew_avatar(head_rel, hand_l_rel, hand_r_rel, move_flags)

@rpc("any_peer", "reliable")
func c_event(kind: String) -> void:
	# gunner actions applied on the host's authoritative tank (co-op only --
	# see the matching cast note in _process())
	var co_tank := _coop_tank()
	if not hosting or co_tank == null:
		return
	match kind:
		"fire":
			co_tank.fire_cannon(false)
		"fire_stick":   # stick fire auto-reloads, as it does solo
			co_tank.fire_cannon(true)
		"breech":
			if not co_tank.loaded and co_tank.ammo > 0:
				co_tank._chamber()
		"rockets":
			co_tank.rockets_armed = true
			co_tank.fire_rockets()
		"restart":
			if not Game.alive:
				Game.restart()
		"battery_on", "battery_off":
			# only the seated driver's switch counts
			if not driver_is_host and co_tank.battery_on != (kind == "battery_on"):
				co_tank.cockpit["controls"]["battery"].flip()

var _snap_seen := false
var _applying_snapshot := false   # a restart the host told us about, not ours

@rpc("authority", "unreliable_ordered")
func s_coop_snap(tank_t: Transform3D, turret_y: float, gun_e: float, hp: float,
		ammo: int, rkts: int, loaded: bool, engine: bool, wave: int, score: int, enemies: Array,
		battery := true) -> void:
	if not _snap_seen:
		_snap_seen = true
		print("[net] first coop snapshot applied (%d enemies)" % enemies.size())
	var co_tank := _coop_tank()
	if co_tank == null:
		return
	co_tank.net_apply(tank_t, turret_y, gun_e, ammo, rkts, loaded, engine)
	_mirror_battery(co_tank, battery)
	Game.hp = hp
	Game.hp_changed.emit(hp)
	if wave != Game.wave:
		Game.set_wave(wave)
	if score != Game.score:
		Game.score = score
		Game.score_changed.emit(score)
	if hp <= 0.0 and Game.alive:
		Game.alive = false
		Game.game_over.emit()
	elif hp > 0.0 and not Game.alive:
		Game.alive = true
		_applying_snapshot = true
		Game.game_restarted.emit()
		_applying_snapshot = false
	if replicas:
		replicas.apply(enemies)

@rpc("authority", "unreliable_ordered")
func s_driver_head(head_rel: Transform3D, hand_l_rel := Transform3D(), hand_r_rel := Transform3D(),
		move_flags := 0) -> void:
	_apply_crew_avatar(head_rel, hand_l_rel, hand_r_rel, move_flags)

@rpc("authority", "reliable")
func s_shot(kind: int, pos: Vector3, vel: Vector3) -> void:
	# visual projectile on the client (damage disabled there)
	if projectiles:
		projectiles.fire(kind, pos, vel, [], true, true)
	_shot_feedback(kind, pos)

# The bang and flash of a shot fired on the other headset. A co-op gunner's own
# cannon used to be silent: it fires on the host and only the shell came back.
func _shot_feedback(kind: int, pos: Vector3) -> void:
	match kind:
		Projectiles.Kind.SHELL:
			Sfx.play_at("cannon", pos, 4.0)
			if fx:
				fx.muzzle_flash(pos, 1.6)
		Projectiles.Kind.ROCKET:
			Sfx.play_at("rocket", pos, 2.0)
			if fx:
				fx.muzzle_flash(pos, 0.9)
		Projectiles.Kind.MG:
			Sfx.play_at("mg", pos, -4.0)

func broadcast_shot(kind: int, pos: Vector3, vel: Vector3) -> void:
	if not (hosting and has_player()):
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_shot", "kind": kind, "pos": _v3(pos), "vel": _v3(vel), "echo": false})
	else:
		s_shot.rpc(kind, pos, vel)

# Client gunner -> host, applied to the authoritative tank (fire/breech/rockets).
# Wrapper so player_tank.gd stays transport-agnostic (was c_event.rpc_id(1,...)).
func send_client_event(kind: String) -> void:
	if not has_player():
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "c_event", "kind": kind, "echo": false})
	else:
		c_event.rpc_id(1, kind)

# ================================================================ VERSUS
func setup_versus(world: Node3D, t: Terrain, p: Projectiles, f: FxPool, my_tank: Node3D) -> void:
	tank = my_tank
	terrain = t
	projectiles = p
	fx = f
	_versus_world = world
	_place_versus_spawn(my_tank)
	Sfx.vo("robot_versus_2", 3, 20.0)  # "Round begin. Fight!"
	# The host arms the shared round clock and owns the tally; a guest mirrors
	# both (s_round, s_score) and gets them again in answer to its hello.
	if hosting:
		_begin_match()
	# Opponent's replica is built lazily once we know their vehicle type (see
	# v_hello/_ensure_remote_vehicle) -- each peer can pick a DIFFERENT vehicle
	# in versus, so there's nothing correct to build synchronously here.
	_ensure_remote_vehicle()
	_send_hello()   # our vehicle may have changed with this level

# Both sides build the same level, so the guest takes the mirrored spawn.
func _place_versus_spawn(v: Node3D) -> void:
	var s := terrain.spawn
	if v is PlayerPlane:
		# already airborne from _respawn(): mirror it, never drag it to the ground
		if client:
			var p := v.global_position
			v.global_transform = Transform3D(Basis(Vector3.UP, PI) * v.global_transform.basis,
				Vector3(-p.x, p.y, -p.z))
		return
	if v is PlayerBoat:
		if not client:
			return       # _respawn() already put it in the water
		for r in [0.0, 20.0, 40.0, 70.0, 110.0, 160.0, 210.0]:
			for i in 16:
				var c: Vector2 = -s + Vector2.from_angle(TAU * i / 16.0) * r
				if terrain.height(c.x, c.y) < -1.6:
					v.global_position = Vector3(c.x, PlayerBoat.WATERLINE - 0.1, c.y)
					v.set("yaw", 0.0)
					return
		# no water on this level: beach it at the mirrored spawn, like the host
	if client:
		v.global_position = Vector3(-s.x, 0, -s.y)
		v.set("yaw", 0.0)   # dynamic: not every vehicle has a `yaw` var
	v.global_position.y = terrain.height(v.global_position.x, v.global_position.z) + 0.04

# In a node tree that is not about to be freed (a queued parent does not mark
# its children).
static func _live(n) -> bool:
	if not is_instance_valid(n):
		return false
	var node: Node = n
	while node:
		if node.is_queued_for_deletion():
			return false
		node = node.get_parent()
	return true

func _on_game_restarted() -> void:
	if Game.mode == Game.Mode.VERSUS and active() and _live(tank):
		_after_versus_respawn.call_deferred()
	elif Game.mode == Game.Mode.COOP and client and not _applying_snapshot and _live(tank):
		# the gunner pulled the restart handle: only the host's restart counts
		# (the host ignores this unless the tank really is destroyed)
		send_client_event("restart")

# After the vehicle's own respawn and EnemyManager's restart, which wipes the
# "enemies" group -- opponent replica included (it vanished for good after your
# first death).
func _after_versus_respawn() -> void:
	if _live(tank):
		_place_versus_spawn(tank)   # both respawned at the same point
	_ensure_remote_vehicle()

# Builds the opponent's replica once both (a) setup_versus() has run (so we
# have `terrain`/`_versus_world`) and (b) their v_hello has told us their
# vehicle type -- called from both places, whichever lands second actually
# builds it. A brief pop-in before the opponent appears is the acceptable
# cost (same idiom as _ensure_crew_avatar()'s lazy co-op build).
func _ensure_remote_vehicle() -> void:
	if Game.mode != Game.Mode.VERSUS or not active() or Game.peer_vehicle == "":
		return
	if not _live(_versus_world) or terrain == null:
		return
	var vtype: int
	match Game.peer_vehicle:
		"jeep": vtype = RemoteVehicle.VehicleType.JEEP
		"boat": vtype = RemoteVehicle.VehicleType.BOAT
		"plane", "biplane": vtype = RemoteVehicle.VehicleType.PLANE
		_: vtype = RemoteVehicle.VehicleType.TANK   # default/safety
	if _live(remote_vehicle):
		if remote_vehicle.type == vtype:
			return
		remote_vehicle.queue_free()
	remote_vehicle = RemoteVehicle.new(vtype)
	_versus_world.add_child(remote_vehicle)
	var s := terrain.spawn
	remote_vehicle.global_position = Vector3(-s.x, terrain.height(-s.x, -s.y) + 0.04, -s.y) if not client \
		else Vector3(s.x, terrain.height(s.x, s.y) + 0.04, s.y)
	_spawn_name_billboard(remote_vehicle, their_id(), Vector3(0, 2.4, 0))

# Only the host counts. A guest reports its own death and waits for s_score, so
# the two headsets can never hold different tallies.
func _on_versus_death() -> void:
	if Game.mode != Game.Mode.VERSUS or not active():
		return
	# dying while waiting for an opponent, or after the result, scores nothing
	if has_player() and not Game.match_over:
		if _transport == Transport.RELAY:
			_relay_send({"type": "evt", "e": "v_i_died", "echo": false})
		else:
			v_i_died.rpc()
		if hosting:
			_count_kill(false)
	get_tree().create_timer(4.0).timeout.connect(func():
		if Game.state == Game.GState.PLAYING and Game.mode == Game.Mode.VERSUS \
				and active() and not Game.alive:
			Game.restart())

# The other side died: on the guest this is only the fanfare.
@rpc("any_peer", "reliable")
func v_i_died() -> void:
	if Game.match_over:
		return
	Sfx.vo("vo_kill", 2, 5.0)
	if fx and _live(remote_vehicle):
		fx.explosion(remote_vehicle.global_position + Vector3(0, 1.5, 0), true, tank.global_position if tank else Vector3.ZERO)
	if hosting:
		_count_kill(true)

@rpc("any_peer", "unreliable_ordered")
func s_versus_state(t: Transform3D, aim_yaw: float, aim_pitch: float, head_rel := Transform3D(),
		hand_l_rel := Transform3D(), hand_r_rel := Transform3D(), move_flags := 0) -> void:
	if _live(remote_vehicle):
		remote_vehicle.net_target(t, aim_yaw, aim_pitch, head_rel, hand_l_rel, hand_r_rel, move_flags)

@rpc("any_peer", "reliable")
func v_shot(kind: int, pos: Vector3, vel: Vector3) -> void:
	if projectiles:
		# visual only; from_player=false so it collides with us, not with the
		# shooter's replica (where it starts, and used to burst at once)
		projectiles.fire(kind, pos, vel, [], false, true)
	_shot_feedback(kind, pos)

func versus_shot(kind: int, pos: Vector3, vel: Vector3) -> void:
	if not (has_player() and Game.mode == Game.Mode.VERSUS):
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "v_shot", "kind": kind, "pos": _v3(pos), "vel": _v3(vel), "echo": false})
	else:
		v_shot.rpc(kind, pos, vel)

# Symmetric pvp damage sent to the victim (from RemoteVehicle.take_damage).
func send_damage(amount: float) -> void:
	if not has_player():
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "v_damage", "amount": amount, "echo": false})
	else:
		v_damage.rpc(amount)

@rpc("any_peer", "reliable")
func v_damage(amount: float) -> void:
	var pvp := amount / Game.diff(0.6, 1.0, 1.35)  # undo diff scale: pvp is symmetric
	# through the vehicle, so the victim hears and feels the hit
	if _live(tank) and tank.has_method("take_damage"):
		tank.take_damage(pvp, tank.global_position + Vector3(0, 1.2, 0))
	else:
		Game.damage_player(pvp)

func _other_team(t: int) -> int:
	return Game.Team.BLUE if t == Game.Team.RED else Game.Team.RED

# ================================================================ round + tally
# The host owns the countdown (Game._process ticks Game.round_left locally on
# the host, then calls tick_round() here to broadcast + detect expiry). The
# client never counts down; it just displays the last s_round() value.
func tick_round(_delta: float) -> void:
	if not hosting or not has_player():
		return
	_round_bcast_t -= _delta
	if _round_bcast_t <= 0.0:
		_round_bcast_t = 0.25   # ~4 Hz is plenty for a visible clock
		_broadcast_round(Game.round_left, Game.round_active, Game.team_mode,
			int(Game.team_score.get(Game.Team.RED, 0)), int(Game.team_score.get(Game.Team.BLUE, 0)))
	if Game.round_active and Game.round_left <= 0.0:
		if Game.mode == Game.Mode.VERSUS:
			_end_match()      # time up: most kills wins
		else:
			# co-op's clock is only a countdown: there is no score to settle
			Game.round_active = false
			_broadcast_round(0.0, false, Game.team_mode, 0, 0)

# Both callers of s_round/s_round_end (above, plus setup_coop()/setup_versus()'s
# initial arm) used to call .rpc() unconditionally -- harmless the moment
# hosting starts (still Transport.ENET then, see host()), but tick_round()
# fires every frame for the rest of the session, including well after a
# LAN-less host has fallen over to Transport.RELAY (host()'s relay-fallback
# timer, see _process()) -- at that point multiplayer.multiplayer_peer is
# null and every one of these ticks threw "Trying to call an RPC while no
# multiplayer peer is active" (confirmed via a live dual-instance relay test,
# 2026-07-06), silently breaking the shared round clock/score sync for any
# cross-network relay session. Mirrors broadcast_shot()/versus_shot()'s
# existing transport branch.
func _broadcast_round(left: float, active: bool, team_mode: bool, red: int, blue: int) -> void:
	if not has_player():
		return
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_round", "left": left, "active": active,
			"tmode": team_mode, "red": red, "blue": blue, "echo": false})
	else:
		s_round.rpc(left, active, team_mode, red, blue)

# Client mirror of the authoritative round state. Never ticks down here.
@rpc("authority", "unreliable_ordered")
func s_round(left: float, active: bool, team_mode: bool, red: int, blue: int) -> void:
	if Game.match_over:
		return       # a clock update that was still in flight
	Game.round_left = left
	Game.round_active = active
	Game.team_mode = team_mode
	Game.team_score = {Game.Team.RED: red, Game.Team.BLUE: blue}
	Game.round_state_changed.emit()

# ---------------------------------------------------------------- match flow
# Versus: first to Game.WIN_KILLS, or most kills when the clock runs out. The
# host decides both the end of a match and the start of the next one.
func _begin_match() -> void:
	Game.start_round(Game.round_len)
	if has_player():
		if _transport == Transport.RELAY:
			_relay_send({"type": "evt", "e": "s_match_start", "echo": false})
		else:
			s_match_start.rpc()
	_broadcast_round(Game.round_left, true, Game.team_mode, 0, 0)
	_broadcast_score()
	Game.kills_changed.emit()

func _count_kill(by_host: bool) -> void:
	if by_host:
		Game.my_kills += 1
	else:
		Game.their_kills += 1
	# 1 v 1: each death is a point for the other player's team
	if Game.team_mode:
		Game.add_team_score(Game.my_team if by_host else _other_team(Game.my_team), 1)
	Game.kills_changed.emit()
	_broadcast_score()
	if Game.match_won():
		_end_match()

func _end_match() -> void:
	_broadcast_match_over(Game.MATCH_BREAK)
	_show_match_result(Game.MATCH_BREAK)

func _show_match_result(break_left: float) -> void:
	var already := Game.match_over
	Game.round_active = false
	Game.match_over = true
	Game.match_break_left = break_left
	Game.match_summary = Game.round_tally()   # this peer's point of view
	if not already:
		Game.round_ended.emit(Game.match_summary)

# Both count the break down for the board; only the host ends it.
func _match_tick(delta: float) -> void:
	if not Game.match_over or Game.state != Game.GState.PLAYING or Game.mode != Game.Mode.VERSUS:
		return
	Game.match_break_left = maxf(0.0, Game.match_break_left - delta)
	if hosting and Game.match_break_left <= 0.0:
		_begin_match()
		Game.restart()     # fresh vehicle, full health, back to the spawn

func _broadcast_score() -> void:
	if not has_player():
		return
	var red := int(Game.team_score.get(Game.Team.RED, 0))
	var blue := int(Game.team_score.get(Game.Team.BLUE, 0))
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_score", "hk": Game.my_kills, "gk": Game.their_kills,
			"red": red, "blue": blue, "echo": false})
	else:
		s_score.rpc(Game.my_kills, Game.their_kills, red, blue)

func _broadcast_match_over(break_left: float) -> void:
	if not has_player():
		return
	var red := int(Game.team_score.get(Game.Team.RED, 0))
	var blue := int(Game.team_score.get(Game.Team.BLUE, 0))
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_match_over", "hk": Game.my_kills, "gk": Game.their_kills,
			"red": red, "blue": blue, "brk": break_left, "echo": false})
	else:
		s_match_over.rpc(Game.my_kills, Game.their_kills, red, blue, break_left)

@rpc("authority", "reliable")
func s_score(host_kills: int, guest_kills: int, red: int, blue: int) -> void:
	Game.my_kills = guest_kills
	Game.their_kills = host_kills
	Game.team_score = {Game.Team.RED: red, Game.Team.BLUE: blue}
	Game.kills_changed.emit()
	Game.round_state_changed.emit()

@rpc("authority", "reliable")
func s_match_over(host_kills: int, guest_kills: int, red: int, blue: int, break_left: float) -> void:
	s_score(host_kills, guest_kills, red, blue)
	_show_match_result(break_left)

@rpc("authority", "reliable")
func s_match_start() -> void:
	var was_over := Game.match_over
	Game.clear_match()
	if was_over and Game.state == Game.GState.PLAYING:
		Game.restart()

# ================================================================ host god-mode
# One small "any_peer authority-checked" surface: only the host acts on these,
# and only the host is allowed to SEND them (host_change_* helpers guard on
# `hosting`). Changing map/mode/difficulty restarts the level with new params
# on BOTH peers; add_bots spawns extra enemies into the running wave.

# Every sender below branches on transport like _broadcast_round() does —
# these five used to call bare .rpc() unconditionally, which THROWS and drops
# the message once a host has fallen back from LAN to the relay (no
# multiplayer peer exists there). Confirmed 2026-07-16 MP audit: over relay,
# a host difficulty/map change desynced the whole session (guest stranded in
# the old level with an orphaned puppet), team-mode toggles never reached the
# guest, and seat swap was a complete no-op in both directions.

func host_change_session(mode: int, level_id: String, diff: int, mutator: String) -> void:
	if not hosting:
		return
	_apply_session_change(mode, level_id, diff, mutator)
	if has_player():
		if _transport == Transport.RELAY:
			_relay_send({"type": "evt", "e": "s_session", "mode": mode, "level": level_id,
				"diff": diff, "mut": mutator, "echo": false})
		else:
			s_session.rpc(mode, level_id, diff, mutator)

func host_add_bots(count: int) -> void:
	# versus replicates no AI: bots would be enemies only the host can see
	if not hosting or Game.mode != Game.Mode.COOP:
		return
	_apply_add_bots(count)
	if has_player():
		# (Functionally host-only — bots reach the guest via the replica
		# snapshot stream — but the bare .rpc() still threw error spam per
		# press over relay, so it branches like the rest.)
		if _transport == Transport.RELAY:
			_relay_send({"type": "evt", "e": "s_add_bots", "count": count, "echo": false})
		else:
			s_add_bots.rpc(count)

func host_set_team_mode(on: bool) -> void:
	if not hosting:
		return
	Game.team_mode = on
	# host RED, client BLUE (only meaningful once teams are on)
	Game.my_team = Game.Team.RED if hosting else Game.Team.BLUE
	# teams switched on mid-match: the points already scored come along
	if on:
		Game.team_score = {Game.Team.RED: Game.my_kills, Game.Team.BLUE: Game.their_kills}
	Game.round_state_changed.emit()
	if has_player():
		_broadcast_score()
		if _transport == Transport.RELAY:
			_relay_send({"type": "evt", "e": "s_team_mode", "on": on, "echo": false})
		else:
			s_team_mode.rpc(on)

@rpc("authority", "reliable")
func s_session(mode: int, level_id: String, diff: int, mutator: String) -> void:
	_apply_session_change(mode, level_id, diff, mutator)

@rpc("authority", "reliable")
func s_add_bots(count: int) -> void:
	_apply_add_bots(count)

@rpc("authority", "reliable")
func s_team_mode(on: bool) -> void:
	Game.team_mode = on
	Game.my_team = Game.Team.RED if hosting else Game.Team.BLUE
	Game.round_state_changed.emit()

# Restart the level with the host's new selection. Routes through main.gd's
# start_game() (same path menu.gd's board uses), so nothing here re-implements
# level construction. Difficulty/mutator apply live; mode/level rebuild.
func _apply_session_change(mode: int, level_id: String, diff: int, mutator: String) -> void:
	# a pause board open across the change showed the old mission, and its START
	# then left the session
	Game.set_paused(false)
	Game.clear_match()
	driver_is_host = true      # a new mission starts in the default seats
	Game.endless = false
	Game.mode = mode
	Game.level_id = level_id
	Game.difficulty = diff
	Game.mutator = mutator
	var m = get_tree().get_first_node_in_group("main")
	if m:
		m.call_deferred("start_game")

# Host-only: drop `count` extra enemy tanks into the live EnemyManager. Client
# receives them through the normal coop snapshot replica stream, so this only
# actually spawns on the host (the sim authority).
func _apply_add_bots(count: int) -> void:
	if not hosting:
		return
	var em := get_tree().get_first_node_in_group("enemy_manager")
	if em and em.has_method("spawn_bots"):
		em.spawn_bots(count)

# ================================================================ seat-swap
# Co-op only: swap which peer drives vs. gunners. Either peer can request it
# (any_peer); the host is the authority that flips driver_is_host and echoes
# the new assignment to the client via s_seats().
func request_seat_swap() -> void:
	if Game.mode != Game.Mode.COOP or not active() or not has_player():
		return
	if hosting:
		_do_seat_swap()
	elif _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "c_swap_seats", "echo": false})
	else:
		c_swap_seats.rpc_id(1)

@rpc("any_peer", "reliable")
func c_swap_seats() -> void:
	if hosting:
		_do_seat_swap()

func _do_seat_swap() -> void:
	driver_is_host = not driver_is_host
	_apply_seat_roles()
	if _transport == Transport.RELAY:
		_relay_send({"type": "evt", "e": "s_seats", "hd": driver_is_host, "echo": false})
	else:
		s_seats.rpc(driver_is_host)
	Sfx.play_at("switch", tank.global_position if tank else Vector3.ZERO, -2.0)

@rpc("authority", "reliable")
func s_seats(host_drives: bool) -> void:
	driver_is_host = host_drives
	_apply_seat_roles()
	Sfx.play_at("switch", tank.global_position if tank else Vector3.ZERO, -2.0)

# ================================================================ names + teams
@rpc("any_peer", "reliable")
func v_hello(pname: String, _team: int, tmode: bool, p_vehicle := "tank") -> void:
	if Game.peer_name == "" and pname != "":
		notice.emit(("%s joined" if hosting else "playing with %s") % pname)
	Game.peer_name = pname
	Game.peer_vehicle = p_vehicle
	# team mode is the host's setting: a joining guest (tmode=false) used to
	# switch it off
	if client:
		Game.team_mode = tmode
		if tmode:   # fixed teams: host RED, client BLUE
			Game.my_team = Game.Team.BLUE
	_refresh_name_billboards()
	Game.round_state_changed.emit()
	# versus: now that we know the peer's vehicle, build (or rebuild, if they
	# picked something else on a reconnect) their replica.
	if Game.mode == Game.Mode.VERSUS:
		_ensure_remote_vehicle()
		if hosting:
			_broadcast_score()
			if Game.match_over:
				_broadcast_match_over(Game.match_break_left)

# Label3D billboard over a peer's head/turret — same idiom as
# energy_drink.gd's brand label (Label3D, billboard-enabled, no depth cull).
# Keyed by the target node so leave()/_refresh can restyle or drop them.
var _name_billboards := {}

func _spawn_name_billboard(target: Node3D, id: int, offset := Vector3(0, 1.9, 0)) -> void:
	if target == null:
		return
	var l := Label3D.new()
	l.text = Game.peer_name if Game.peer_name != "" else "Player"
	l.font_size = 96
	l.pixel_size = 0.0016
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.no_depth_test = true
	l.modulate = Game.team_tint(_team_for(id)) if Game.team_mode else AvatarCosmetics.tint_for(id)
	l.position = offset
	l.visible = Game.peer_name != ""
	# co-op hangs it over the tank you sit in: never draw it that close
	l.visibility_range_begin = 3.5
	target.add_child(l)
	_name_billboards[target] = l

func _team_for(id: int) -> int:
	# host is RED, client is BLUE (see host_set_team_mode); `id` is that peer's
	# AvatarCosmetics id, so map HOST->RED, CLIENT->BLUE.
	return Game.Team.RED if id == AvatarCosmetics.PlayerId.HOST else Game.Team.BLUE

func _refresh_name_billboards() -> void:
	for target in _name_billboards.keys():
		if not is_instance_valid(target):
			continue
		var l: Label3D = _name_billboards[target]
		l.text = Game.peer_name if Game.peer_name != "" else "Player"
		l.visible = Game.peer_name != ""
		l.modulate = Game.team_tint(_team_for(their_id())) if Game.team_mode else AvatarCosmetics.tint_for(their_id())

# ================================================================ avatars
# Rec Room energy: round head, big visor body. AvatarRig (scripts/
# avatar_rig.gd) absorbs the old hand-built mesh here — SEATED mode is the
# same legless bean, now with arms that track the gunner's hands.
var _crew_avatar: AvatarRig = null

# Team mode recolors avatars by team (host RED, client BLUE) instead of by
# per-player id — a single knob so crew-avatar + remote-tank + name billboard
# all agree on the same color scheme.
func _avatar_tint(id: int) -> Color:
	return Game.team_tint(_team_for(id)) if Game.team_mode else AvatarCosmetics.tint_for(id)

func _ensure_crew_avatar() -> void:
	# is_instance_valid, NOT == null: the avatar is freed with the tank on
	# world teardown, and a freed instance doesn't equal null -- the old check
	# meant the crew body never respawned in any later session (2026-07-16).
	if not is_instance_valid(_crew_avatar) and tank:
		_crew_avatar = AvatarRig.new()
		tank.add_child(_crew_avatar)
		_crew_avatar.configure(AvatarRig.Mode.SEATED, _avatar_tint(their_id()))
		CockpitBuilder.set_interior_layer(_crew_avatar)

func _my_head_rel() -> Transform3D:
	var m = get_tree().get_first_node_in_group("main")
	if m and tank and m.rig and m.rig.get("camera"):
		return tank.global_transform.affine_inverse() * m.rig.camera.global_transform
	return Transform3D()

## Sibling to _my_head_rel() — hand transform relative to the tank. left=true
## for hand_l, false for hand_r. Returns identity if no hand tracking exists
## (e.g. DesktopRig has no hand_l/hand_r at all).
func _my_hand_rel(left: bool) -> Transform3D:
	var m = get_tree().get_first_node_in_group("main")
	if not (m and tank and m.rig):
		return Transform3D()
	var hand = m.rig.get("hand_l") if left else m.rig.get("hand_r")
	if hand == null:
		return Transform3D()
	return tank.global_transform.affine_inverse() * hand.global_transform

## Stub returning 0 until Phase A's on-foot locomotion exposes real
## sprint/climb/grapple state through a queryable API — flagged dependency,
## see the plan's Phase B section on "both-players-on-foot-simultaneously".
## Seated driver/gunner crew never sprint/climb/grapple anyway, so 0 is
## correct today, not just a placeholder.
func _my_move_flags() -> int:
	return 0

func _apply_crew_avatar(head_rel: Transform3D, hand_l_rel: Transform3D, hand_r_rel: Transform3D, move_flags: int) -> void:
	_ensure_crew_avatar()
	if _crew_avatar:
		_crew_avatar.set_net_target(head_rel, hand_l_rel, hand_r_rel, move_flags)

# Both co-op seats are the same spot in the tank, so the other player's head and
# visor sat on your own eyes and blacked out the view. Hide them while they
# overlap (lean apart, or step outside, and they are back).
func _unblock_view() -> void:
	if not is_instance_valid(_crew_avatar):
		return
	var m = get_tree().get_first_node_in_group("main")
	var head: Node3D = _crew_avatar.get_node_or_null("Head")
	if m == null or head == null or not is_instance_valid(m.rig) or m.rig.get("camera") == null:
		return
	var apart: float = head.global_position.distance_to(m.rig.camera.global_position)
	if apart < 0.5:
		_crew_avatar.visible = false
	elif apart > 0.65:
		_crew_avatar.visible = true

# ================================================================ replicas
class RemoteVehicle:
	extends CharacterBody3D

	# Local to versus-mode replication -- deliberately NOT ReplicaPool's enemy-
	# type ints (co-op's "type 3" means gunner infantry there; reusing that
	# numbering here would be a confusing coincidence, not a shared meaning).
	enum VehicleType { TANK, JEEP, BOAT, PLANE }

	# Tank-sized box was the only option pre-refactor; a jeep/boat/plane
	# replica with a tank hitbox is an immediately-visible correctness bug,
	# not a cosmetic one -- kept as a small per-type table instead.
	const _HITBOX_SIZE := {
		VehicleType.TANK: Vector3(3.2, 1.4, 6.2),
		VehicleType.JEEP: Vector3(1.8, 1.6, 3.4),
		VehicleType.BOAT: Vector3(2.0, 1.4, 5.0),
		VehicleType.PLANE: Vector3(6.0, 1.6, 6.0),
	}

	var type: int
	var turret: Node3D          # only tank has a genuinely separate turret mesh to spin (see _ready())
	var _avatar: AvatarRig
	var _target := Transform3D()
	var _turret_y := 0.0
	var _has_target := false

	func _init(p_type: int) -> void:
		type = p_type
		collision_layer = 4
		collision_mask = 0
		add_to_group("enemies")

	func _ready() -> void:
		match type:
			VehicleType.JEEP:
				EnemyLight.Jeep._build()
				var m := MeshInstance3D.new()
				m.mesh = EnemyLight.Jeep._mesh
				add_child(m)
			VehicleType.BOAT:
				EnemyShip._build()
				var m := MeshInstance3D.new()
				m.mesh = EnemyShip._mesh
				add_child(m)
			VehicleType.PLANE:
				EnemyPlane._build_mesh()
				var m := MeshInstance3D.new()
				m.mesh = EnemyPlane._mesh
				add_child(m)
			_:  # TANK -- the only type with a real separate turret node, so it's
				# the only one that visually shows the opponent's aim (see
				# net_target()/_physics_process()). Jeep/boat meshes are single
				# unified ArrayMesh blobs (gun built into the hull mesh, not a
				# separable sub-mesh) -- splitting those is real extra scope
				# (touches enemy_light.gd/enemy_ship.gd), so v1 replicates their
				# position only; their gun doesn't visibly track aim yet.
				EnemyTank._build_meshes()
				var hull := MeshInstance3D.new()
				hull.mesh = EnemyTank._hull_mesh
				add_child(hull)
				turret = Node3D.new()
				turret.position = Vector3(0, 1.45, -0.2)
				add_child(turret)
				var tm := MeshInstance3D.new()
				tm.mesh = EnemyTank._turret_mesh
				turret.add_child(tm)
		# the other kid, peeking out of the hatch/cockpit -- rides on the
		# turret when there is one (tank), else on the hull root directly.
		_avatar = AvatarRig.new()
		_avatar.position = Vector3(-0.28, 1.15, 0.25)
		(turret if turret else self).add_child(_avatar)
		_avatar.configure(AvatarRig.Mode.SEATED, NetManager._avatar_tint(NetManager.their_id()))
		if Game.mutator == "balloon":
			Game.balloonize(self)
		var shape := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = _HITBOX_SIZE.get(type, _HITBOX_SIZE[VehicleType.TANK])
		shape.shape = box
		shape.position = Vector3(0, 1.0, 0)
		add_child(shape)

	func net_target(t: Transform3D, aim_yaw: float, _aim_pitch: float, head_rel := Transform3D(),
			hand_l_rel := Transform3D(), hand_r_rel := Transform3D(), move_flags := 0) -> void:
		_target = t
		_turret_y = aim_yaw
		_has_target = true
		if _avatar and head_rel != Transform3D():
			_avatar.set_net_target(head_rel, hand_l_rel, hand_r_rel, move_flags)

	func _physics_process(delta: float) -> void:
		if not _has_target:
			return
		global_transform = global_transform.interpolate_with(_target, clampf(10.0 * delta, 0, 1))
		if turret:
			turret.rotation.y = lerp_angle(turret.rotation.y, _turret_y, clampf(10.0 * delta, 0, 1))

	func take_damage(amount: float, at: Vector3) -> void:
		Sfx.play_at("hit", at, -4.0)
		NetManager.send_damage(amount)   # routes to ENet rpc or relay


class ReplicaPool:
	extends Node3D

	var _nodes := {}   # net id -> {root, turret, type}

	func apply(enemies: Array) -> void:
		var seen := {}
		for e in enemies:
			var type: int = e[0]
			var id: int = e[1]
			var t: Transform3D = e[2]
			var aux: float = e[3]
			seen[id] = true
			if not _nodes.has(id):
				# a commander's angle is a whole COMMANDER_TURN up, so it is never below
				# this. A 0.8.0 host sends its raw angle, which winds past half a turn
				# on any tank that has tracked a target round its back: not a commander.
				_nodes[id] = _spawn(type, aux > NetManager.COMMANDER_TURN - PI - 0.1)
				_nodes[id].root.global_transform = t
			var n: Dictionary = _nodes[id]
			n.root.set_meta("target", t)
			if n.turret:
				n.turret.rotation.y = aux
		for id in _nodes.keys():
			if not seen.has(id):
				_nodes[id].root.queue_free()
				_nodes.erase(id)

	func _physics_process(delta: float) -> void:
		for id in _nodes:
			var n: Dictionary = _nodes[id]
			var target = n.root.get_meta("target", null)
			if target != null:
				n.root.global_transform = n.root.global_transform.interpolate_with(target, clampf(12.0 * delta, 0, 1))

	func _spawn(type: int, commander := false) -> Dictionary:
		var root := Node3D.new()
		add_child(root)
		var turret: Node3D = null
		match type:
			0:
				EnemyTank._build_meshes()
				var h := MeshInstance3D.new()
				h.mesh = EnemyTank._cmd_hull if commander else EnemyTank._hull_mesh
				root.add_child(h)
				turret = Node3D.new()
				turret.position = Vector3(0, 1.45, -0.2)
				root.add_child(turret)
				var tm := MeshInstance3D.new()
				tm.mesh = EnemyTank._cmd_turret if commander else EnemyTank._turret_mesh
				turret.add_child(tm)
			1:
				EnemyPlane._build_mesh()
				var m := MeshInstance3D.new()
				m.mesh = EnemyPlane._mesh
				root.add_child(m)
			2:
				EnemyLight.Jeep._build()
				var m := MeshInstance3D.new()
				m.mesh = EnemyLight.Jeep._mesh
				root.add_child(m)
			3:
				EnemyLight.Gunner.dress(root)
			4:
				EnemyLight.Mortar._build()
				var m := MeshInstance3D.new()
				m.mesh = EnemyLight.Mortar._mesh
				root.add_child(m)
			5:
				EnemyShip._build()
				var m := MeshInstance3D.new()
				m.mesh = EnemyShip._mesh
				root.add_child(m)
		return {"root": root, "turret": turret, "type": type}
