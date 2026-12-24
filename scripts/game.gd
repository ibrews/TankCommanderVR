# Autoload: global game state, mode/level/difficulty selection, scoring,
# player HP, restart flow.
extends Node

signal hp_changed(hp: float)
signal score_changed(score: int)
signal wave_changed(wave: int)
signal game_over
signal scored(points: int, at: Vector3)   # a kill or penalty with a place on the map
signal player_hit(from: Vector3)          # where incoming damage came from
signal game_restarted
signal kills_changed  # versus scoreboard
signal round_state_changed  # round timer/team-mode HUD refresh
signal round_ended(summary: Dictionary)  # end-of-round tally screen

const WIN_KILLS := 5       # versus: first to this many kills (or team points)
const MATCH_BREAK := 8.0   # seconds the result stays up before the next match

const MAX_HP := 100.0

enum Mode { SOLO, COOP, VERSUS, PLANE }
enum GState { MENU, PLAYING }
enum PlayerMode { SEATED, ON_FOOT }
enum Team { NONE, RED, BLUE }  # NONE = free-for-all (no team split)

var mode: int = Mode.SOLO
var level_id := "outdoor"
var difficulty := 1        # 0 easy, 1 medium, 2 hard
var mutator := ""          # "", "lowg", "underwater", "balloon", "paintball"
var vehicle := "tank"      # "tank", "plane", "biplane", "heli", "runner"
var time_of_day := 0       # 0 day, 1 golden hour, 2 night
var time_night: bool:
	get:
		return time_of_day == 2
	set(v):
		time_of_day = 2 if v else 0
var player_lights := false
var noise_t := 0.0         # seconds since the player made big noise (reveals you)
var state: int = GState.MENU
var endless := false       # cycle to a random new level every few waves
var travel_carry := {}     # score/hp/wave preserved across an endless travel
var help_on := true        # coaching VO + written hints (menu-toggleable)
signal ui_visibility_changed(visible_: bool)
var ui_visible := true     # cockpit HUD labels (ammo/score/plaque/hint) — left-Y button toggle
## Three camera modes: cockpit first-person, a near chase cam, and a far
## chase cam another 20' further back (Alex, 2026-07-06). `third_person`
## stays a plain bool (computed from cam_mode) rather than being replaced
## outright — every existing "if Game.third_person" call site (avatar
## visibility, auto-start-if-third-person, the menu's view label, ambience)
## only ever cared about "am I out of the cockpit," which both non-FIRST
## modes still satisfy; only the actual camera-positioning code
## (xr_rig.gd/desktop_rig.gd) needs to look at cam_mode for which distance.
enum CamMode { FIRST, THIRD, FAR }
var cam_mode: int = CamMode.FIRST
var third_person: bool:
	get: return cam_mode != CamMode.FIRST
	set(v): cam_mode = CamMode.THIRD if v else CamMode.FIRST
# On-foot (Runner) locomotion prefs — menu-toggleable, see menu.gd's
# "turntoggle"/"sprinttoggle" buttons and xr_rig.gd's on-foot movement setup.
var smooth_turn := false   # false = SNAP turn (default, matches the game's prior no-turn-provider
                           # feel most closely — discrete steps, not a continuous sweep), true = SMOOTH
var sprint_stick := true   # stick-forward-past-threshold sprint, layered alongside arm-swing sprint
# Send the previous session's game log to us on the next launch (menu switch).
var auto_logs := true
# Random id made up by this install, so several logs from one headset can be told
# apart. Never a hardware id (Meta's data policy forbids those); reinstalling
# changes it.
var install_id := ""
var player_mode: int = PlayerMode.SEATED  # SEATED = in a vehicle cockpit, ON_FOOT = walking around
var paused := false  # mid-mission pause (menu button) — world/level stays alive, unlike GState.MENU
# What the player last launched, so the hangar offers it again (persisted).
var last_setup: Dictionary = {}
# Best solo score and wave per battlefield (persisted). Keyed by level id, or
# "endless". run_key is the battlefield the current score belongs to; it is set
# after the mission resets, so a finishing score is filed under the right one.
var records: Dictionary = {}
var run_key := ""
var new_record := ""           # key of the record just beaten, for the menu

signal camera_mode_changed(third: bool)
signal pause_changed(is_paused: bool)

func toggle_camera_mode() -> void:
	cam_mode = (cam_mode + 1) % 3
	camera_mode_changed.emit(third_person)

func toggle_ui() -> void:
	ui_visible = not ui_visible
	ui_visibility_changed.emit(ui_visible)

# Menu button while PLAYING pauses in place rather than tearing down the level
# (Alex: "going back to the menu shouldn't kick you out of your current
# level... pressing it again puts you back in your current game"). Only
# actually stops the clock in SOLO — pausing SceneTree time in COOP/VERSUS
# would desync the other peer, who has no way to know we've stopped, so
# multiplayer just shows the panel without freezing anything.
func toggle_pause() -> void:
	if state != GState.PLAYING:
		return
	paused = not paused
	get_tree().paused = paused and mode == Mode.SOLO
	pause_changed.emit(paused)

func set_paused(v: bool) -> void:
	if paused == v or state != GState.PLAYING:
		return
	paused = v
	get_tree().paused = paused and mode == Mode.SOLO
	pause_changed.emit(paused)

func make_noise() -> void:
	noise_t = Tune.v("noise_reveal_time")

# stealth: how far enemies can spot the player right now (fraction of day range)
func detect_scale() -> float:
	if noise_t > 0.0:
		return 1.2
	if not time_night:
		return 1.0
	return Tune.v("detect_night_lit") if player_lights else Tune.v("detect_night_dark")

const PAINT_COLORS := [
	Color(1.0, 0.2, 0.3), Color(0.2, 0.6, 1.0), Color(0.3, 1.0, 0.3),
	Color(1.0, 0.85, 0.1), Color(1.0, 0.4, 0.9), Color(0.5, 0.3, 1.0),
	Color(1.0, 0.55, 0.1),
]

func grav_scale() -> float:
	match mutator:
		"lowg": return 0.15
		"underwater": return 0.45
		_: return 1.0

func speed_scale() -> float:
	return Tune.v("underwater_speed") if mutator == "underwater" else 1.0

func fall_g() -> float:
	match mutator:
		"lowg": return Tune.v("lowg_gravity")
		"underwater": return 5.0
		_: return 26.0

func bounce() -> float:
	return Tune.v("bounce_restitution") if mutator == "lowg" else 0.05

func paint_color() -> Color:
	return PAINT_COLORS[rng.randi() % PAINT_COLORS.size()]

# balloon mode: repaint every mesh under a node in bright party colors
func balloonize(node: Node) -> void:
	if node is MeshInstance3D:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color.from_hsv(rng.randf(), 0.85, 1.0)
		m.roughness = 0.12
		m.metallic = 0.05
		m.metallic_specular = 0.9
		node.material_override = m
	for c in node.get_children():
		balloonize(c)

var hp := MAX_HP
var score := 0
var wave := 0
var alive := true
var time_since_damage := 999.0
var rng := RandomNumberGenerator.new()

# versus
var my_kills := 0
var their_kills := 0

# ---- multiplayer round + teams (see net.gd for the RPC surface) ----
# Round is a countdown (VERSUS duel / optional COOP wave-survival framing).
# round_active + round_left are AUTHORITATIVE on the host and replicated to
# the client via NetManager.s_round(); the client never counts down itself
# (avoids clock drift), it just displays the last broadcast value.
var round_len := 300.0        # 5 min default, host-configurable in-session
var round_left := 0.0
var round_active := false
var team_mode := false        # false = free-for-all, true = 2-team split
var my_team: int = Team.NONE
var team_score := {Team.RED: 0, Team.BLUE: 0}
# Versus only: a match has been decided and the next one has not started. The
# host decides both edges; a guest mirrors them (see net.gd).
var match_over := false
var match_summary := {}       # round_tally() of the decided match, this peer's view
var match_break_left := 0.0
var display_name := ""        # self-reported, sent at connect (see net.gd)
var peer_name := ""           # the other player's reported name
var peer_vehicle := ""        # the other player's reported vehicle (versus mode; see net.gd v_hello)

# fun default the player can keep or edit in the lobby
func default_name() -> String:
	# global randi(), not `rng`: rng has a fixed seed, which gave every headset
	# the same "random" name
	return "Tanker_%03d" % (randi() % 1000)

func team_tint(t: int) -> Color:
	match t:
		Team.RED: return Color(0.9, 0.25, 0.2)
		Team.BLUE: return Color(0.2, 0.5, 0.95)
		_: return Color.WHITE

func team_name(t: int) -> String:
	match t:
		Team.RED: return "RED"
		Team.BLUE: return "BLUE"
		_: return ""

func start_round(length: float) -> void:
	round_len = length
	round_left = length
	round_active = true
	my_kills = 0
	their_kills = 0
	team_score = {Team.RED: 0, Team.BLUE: 0}
	clear_match()
	round_state_changed.emit()

func clear_match() -> void:
	match_over = false
	match_summary = {}
	match_break_left = 0.0

# Has either side reached the kill (or team point) target?
func match_won() -> bool:
	if team_mode:
		return maxi(int(team_score.get(Team.RED, 0)), int(team_score.get(Team.BLUE, 0))) >= WIN_KILLS
	return maxi(my_kills, their_kills) >= WIN_KILLS

func add_team_score(team: int, points: int) -> void:
	if team == Team.NONE:
		return
	team_score[team] = int(team_score.get(team, 0)) + points
	round_state_changed.emit()

# End-of-round tally. Winner is decided by kills (FFA) or team score.
func round_tally() -> Dictionary:
	var summary := {"team_mode": team_mode}
	if team_mode:
		var r: int = int(team_score.get(Team.RED, 0))
		var b: int = int(team_score.get(Team.BLUE, 0))
		summary["red"] = r
		summary["blue"] = b
		summary["winner"] = "TIE" if r == b else ("RED" if r > b else "BLUE")
	else:
		summary["you"] = my_kills
		summary["them"] = their_kills
		summary["winner"] = "TIE" if my_kills == their_kills else ("YOU" if my_kills > their_kills else "THEM")
	return summary

func _ready() -> void:
	rng.seed = 20260702
	var cf := ConfigFile.new()
	if cf.load("user://prefs.cfg") == OK:
		help_on = cf.get_value("prefs", "help_on", true)
		smooth_turn = cf.get_value("prefs", "smooth_turn", false)
		sprint_stick = cf.get_value("prefs", "sprint_stick", true)
		auto_logs = cf.get_value("prefs", "auto_logs", true)
		install_id = cf.get_value("prefs", "install_id", "")
	if install_id == "":
		install_id = Crypto.new().generate_random_bytes(8).hex_encode()
		save_prefs()
		display_name = cf.get_value("prefs", "display_name", "")
		last_setup = cf.get_value("prefs", "last_setup", {})
		records = cf.get_value("prefs", "records", {})

func save_prefs() -> void:
	var cf := ConfigFile.new()
	cf.set_value("prefs", "help_on", help_on)
	cf.set_value("prefs", "smooth_turn", smooth_turn)
	cf.set_value("prefs", "sprint_stick", sprint_stick)
	cf.set_value("prefs", "auto_logs", auto_logs)
	cf.set_value("prefs", "install_id", install_id)
	cf.set_value("prefs", "display_name", display_name)
	cf.set_value("prefs", "last_setup", last_setup)
	cf.set_value("prefs", "records", records)
	cf.save("user://prefs.cfg")

func remember_setup() -> void:
	last_setup = {"mode": mode, "level": level_id, "diff": difficulty, "mut": mutator,
		"vehicle": vehicle, "time": time_of_day, "endless": endless}
	save_prefs()

func diff(easy: float, med: float, hard: float) -> float:
	return [easy, med, hard][clampi(difficulty, 0, 2)]

func diff_name() -> String:
	return ["EASY", "MEDIUM", "HARD"][clampi(difficulty, 0, 2)]

func _process(delta: float) -> void:
	noise_t = maxf(0.0, noise_t - delta)
	if alive and state == GState.PLAYING:
		time_since_damage += delta
		if time_since_damage > Tune.v("hp_regen_delay") and hp < MAX_HP:
			hp = minf(hp + Tune.v("hp_regen_rate") * diff(4.0 / 3.0, 1.0, 2.0 / 3.0) * delta, MAX_HP)
			hp_changed.emit(hp)
	# Round countdown ticks only on the authoritative side (host, or solo) —
	# the client mirrors round_left from NetManager.s_round() to avoid clock
	# drift. NetManager.tick_round() below fires round_ended when it hits 0.
	if round_active and state == GState.PLAYING and (not NetManager.active() or NetManager.hosting):
		round_left = maxf(0.0, round_left - delta)
		NetManager.tick_round(delta)

func damage_player(amount: float) -> void:
	# nothing hurts between matches: the result is in and everyone respawns
	if not alive or state != GState.PLAYING or match_over:
		return
	hp -= amount * diff(0.6, 1.0, 1.35)
	time_since_damage = 0.0
	hp_changed.emit(hp)
	if hp <= 0.0:
		hp = 0.0
		alive = false
		submit_record()
		game_over.emit()

func add_score(points: int, at: Vector3 = Vector3.INF) -> void:
	score += points
	score_changed.emit(score)
	if at.is_finite():
		scored.emit(points, at)

func report_hit(from: Vector3) -> void:
	if alive and state == GState.PLAYING:
		player_hit.emit(from)

func set_wave(w: int) -> void:
	wave = w
	wave_changed.emit(w)

# Returns true when the current score beats the stored best.
func submit_record() -> bool:
	if mode != Mode.SOLO or run_key == "" or run_key == "debug" or score <= 0:
		return false
	var best: Dictionary = records.get(run_key, {"score": 0, "wave": 0})
	var beat: bool = score > int(best.score)
	if beat or wave > int(best.wave):
		records[run_key] = {"score": maxi(score, int(best.score)), "wave": maxi(wave, int(best.wave))}
		if beat:
			new_record = run_key
		save_prefs()
	return beat

func restart() -> void:
	submit_record()
	hp = MAX_HP
	score = 0
	wave = 0
	alive = true
	time_since_damage = 999.0
	# Only force SEATED for a vehicle-death respawn. Left-stick-click's
	# generic "reset" binding (xr_rig.gd) calls restart() from ON_FOOT too —
	# forcing SEATED there with no vehicle to seat into broke the rig's
	# per-frame branch (xr_rig.gd checks player_mode == ON_FOOT for its
	# on-foot movement/camera feed, else assumes a seated vehicle exists),
	# leaving the player stuck in neither state — reported as a black/frozen
	# screen in runner mode. Found live 2026-07-06.
	if player_mode != PlayerMode.ON_FOOT:
		player_mode = PlayerMode.SEATED
	# NOTE: my_kills/their_kills/team_score are NOT cleared here — versus
	# respawns the tank via restart() after every death, and the running
	# scoreboard must survive that. Kills reset only at a fresh round start
	# (start_round()), not on a respawn.
	if not travel_carry.is_empty():
		# endless travel: the fight continues on a new battlefield
		score = travel_carry.score
		wave = travel_carry.wave
		hp = maxf(travel_carry.hp, 45.0)   # arriving patches you up a bit
		travel_carry = {}
	hp_changed.emit(hp)
	score_changed.emit(score)
	game_restarted.emit()
