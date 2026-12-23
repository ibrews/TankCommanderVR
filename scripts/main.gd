# Entry point v2: menu hangar <-> game world lifecycle, rig management,
# solo / co-op / versus / plane modes, perf logging, smoke/shots test modes.
extends Node3D

var terrain: Terrain
var fx: FxPool
var projectiles: Projectiles
var player: PlayerTank
var plane: PlayerPlane
var rig: Node3D           # XRRig or DesktopRig
var world: Node3D         # container for the current level
var current_vehicle: Node3D  # the tank/plane/boat/heli for this mission, if any — null for "runner"
var hangar: Node3D
var menu: MainMenu
var sun: DirectionalLight3D
var fill: DirectionalLight3D
var env: Environment
var _sky_mat: ProceduralSkyMaterial
var _demo := false
var _demo_t := 0.0

var _perf_t := 0.0
var _smoke_frames := -1

# Local player's own body (Alex: "make sure I have a full avatar" — until now
# AvatarRig only ever got attached to REMOTE crew/NPCs, net.gd's own
# update_live() call sites, never to the local player themselves). One
# instance survives the seated<->on-foot transition, same idiom as
# net.gd's _crew_avatar / AvatarRig.configure()'s own doc comment.
var _local_avatar: AvatarRig = null
var _pause_lobby: MainMenu = null
# Bumped every time a mission starts or ends, so a delayed callback can tell
# it belongs to a mission that is already over.
var _mission_serial := 0
var _mission_time := 0        # time of day the running mission was built with
const Hud := preload("res://scripts/hud.gd")
var hud: Hud

func _ready() -> void:
	add_to_group("main")
	_setup_environment()
	_setup_rig()
	hud = Hud.new(self)
	add_child(hud)
	NetManager.relay_status.connect(_on_net_status)
	var args := OS.get_cmdline_user_args()
	# Test/automation hooks below all assume to_menu()/start_game() has
	# already run synchronously by the end of _ready() (menu exists at frame
	# 0, timers are queued against a live scene) — the splash's whole point
	# is delaying that, so any hook still in flight skips it entirely.
	var skip_splash := ("--smoke" in args or "--shots" in args or "--disaster" in args
		or "--rain" in args or "--mp-host" in args or "--mp-join" in args or "--xr-audit" in args)
	if skip_splash:
		to_menu()
	else:
		_show_splash()
	_check_autostart()
	# Solo playtesting has nobody watching — these are what let a future
	# session see what actually happened without live narration. See
	# event_log.gd for why this is a local user://events.jsonl file (pulled
	# via adb/HzOSDevMCP) and not a network upload.
	Game.game_over.connect(func(): EventLog.log_event("game_over", {"score": Game.score, "wave": Game.wave}))
	Game.wave_changed.connect(func(w): EventLog.log_event("wave_start", {"wave": w}))
	# Alex: "dying should send me back to the lobby." Scoped to SOLO —
	# COOP/VERSUS already have their own death handling (net.gd's
	# _on_versus_death, enemy_manager stopping waves) and yanking every
	# player to the hangar on any one death isn't obviously right there.
	# Delay matches the existing death fanfare (smoke, sting, "vo_gameover"
	# ~5s) so it reads as a beat, not an instant cut.
	Game.game_over.connect(func():
		if Game.mode == Game.Mode.SOLO:
			var serial := _mission_serial
			# process_always=false: opening the pause board holds the return
			get_tree().create_timer(4.0, false).timeout.connect(func():
				if serial == _mission_serial and not Game.alive:
					to_menu()))
	if "--smoke" in args:
		_smoke_frames = 200
		print("[smoke] starting smoke test")
	if "--shots" in args:
		_run_shot_sequence()
	if "--previewtest" in args:
		_run_preview_test()
	if "--simshot" in args:
		# XR-simulator litmus: the XR swapchain isn't readable from the main
		# window viewport (black), so mirror the XR camera into a SubViewport
		# in the same World3D and save THAT every 2s (out/sim_shot_N.png).
		var svp := SubViewport.new()
		svp.size = Vector2i(1024, 1024)
		svp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		add_child(svp)
		var mirror_cam := Camera3D.new()
		mirror_cam.cull_mask = 0xFFFFF
		svp.add_child(mirror_cam)
		var upd := Timer.new()
		upd.wait_time = 0.05
		upd.timeout.connect(func() -> void:
			var xr_cam := get_viewport().get_camera_3d()
			if xr_cam:
				mirror_cam.global_transform = xr_cam.global_transform)
		add_child(upd)
		upd.start()
		var shot_i := [0]
		var t := Timer.new()
		t.wait_time = 2.0
		t.timeout.connect(func() -> void:
			var img := svp.get_texture().get_image()
			DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://out"))
			img.save_png(ProjectSettings.globalize_path("res://out/sim_shot_%d.png" % shot_i[0]))
			print("[simshot] saved ", shot_i[0])
			if rig is XRRig:
				var hl: XRController3D = rig.hand_l
				var hr: XRController3D = rig.hand_r
				print("[simshot] L ctl=%s glove=%s hnd=%s | R ctl=%s glove=%s hnd=%s" % [
					hl.get_has_tracking_data(), rig.hand_l.glove.visible,
					rig.hand_l_mesh.get_has_tracking_data(),
					hr.get_has_tracking_data(), rig.hand_r.glove.visible,
					rig.hand_r_mesh.get_has_tracking_data()])
			shot_i[0] += 1)
		add_child(t)
		t.start()
	if "--disaster" in args:
		get_tree().create_timer(9.0).timeout.connect(func():
			var w: Weather = get_tree().get_first_node_in_group("weather")
			if w:
				w.start_disaster(["tornado", "volcano", "hurricane"][Game.rng.randi() % 3]))
	if "--rain" in args:
		# Deterministic real-weather screenshot capture — the rain/lightning
		# system (weather.gd's SkyState machine) otherwise only fires on a
		# random ~22% timer check, so docs/screenshots/ never actually got a
		# real rain shot (the existing "disaster_" prefix is the separate
		# tornado/volcano/hurricane easter egg, not this). Self-contained:
		# starts a level directly (same fields autostart.cfg sets), drives,
		# forces the storm, waits out its ~12s BUILDING phase, screenshots.
		get_tree().create_timer(1.0).timeout.connect(func():
			Game.mode = Game.Mode.SOLO
			Game.level_id = "beach"
			Game.difficulty = 1
			Game.mutator = ""
			Game.vehicle = "tank"
			Game.time_of_day = 0
			start_game()
			get_tree().create_timer(2.0).timeout.connect(func():
				if player:
					player.quick_start()
					player.set_stick_drive(Vector2(0.2, 1.0))
				var w: Weather = get_tree().get_first_node_in_group("weather")
				if w:
					w.force_storm(1.0, 60.0)
				get_tree().create_timer(13.0).timeout.connect(func():
					var cam: Camera3D = rig.get("camera")
					cam.top_level = true
					var p: Vector3 = player.global_position
					cam.global_position = p + Vector3(-7.0, 4.5, -9.0)
					cam.look_at(p + Vector3(0, 1.5, 0))
					_shot(cam, "rain_storm")
					get_tree().quit(0))))
	# --vs-vehicle=<name> is a shared modifier for both --mp-host/--mp-join
	# below: switches the host to VERSUS (client inherits it via the beacon
	# handshake automatically) and sets this instance's own Game.vehicle --
	# lets a two-desktop-instance run smoke-test versus mode with mixed
	# vehicles (e.g. host=jeep, client=tank) without needing two headsets.
	for a in args:
		if a.begins_with("--vs-vehicle="):
			Game.vehicle = a.substr("--vs-vehicle=".length())
	if "--mp-host" in args:
		Game.mode = Game.Mode.VERSUS if "--versus" in args else Game.Mode.COOP
		Game.level_id = "outdoor"
		NetManager.host()
		start_game()
		get_tree().create_timer(18.0).timeout.connect(func():
			print("[mp-test] host peers=", multiplayer.get_peers().size())
			get_tree().quit(0))
	if "--mp-join" in args:
		NetManager.join_found.connect(func(cfg):
			Game.mode = cfg.mode
			Game.level_id = cfg.level
			Game.difficulty = cfg.diff
			start_game()
			print("[mp-test] client joined, level=", cfg.level), CONNECT_ONE_SHOT)
		NetManager.search()
		get_tree().create_timer(22.0).timeout.connect(func():
			print("[mp-test] client done, connected=", multiplayer.multiplayer_peer != null and multiplayer.get_peers().size() > 0)
			get_tree().quit(0))

# ---------------------------------------------------------------- environment
func _setup_environment() -> void:
	env = Environment.new()
	_sky_mat = ProceduralSkyMaterial.new()
	var sky_mat := _sky_mat
	sky_mat.sky_top_color = Color(0.28, 0.42, 0.66)
	sky_mat.sky_horizon_color = Color(0.66, 0.60, 0.50)
	sky_mat.ground_bottom_color = Color(0.32, 0.28, 0.22)
	sky_mat.ground_horizon_color = Color(0.60, 0.54, 0.46)
	sky_mat.sun_angle_max = 22.0
	# Procedural cloud cover (2026-07-30 visual pass): ProceduralSkyMaterial
	# has a sky_cover slot — an equirect texture multiplied by
	# sky_cover_modulate — so clouds need no custom sky shader at all. Baked
	# once at boot from FastNoiseLite; sampled on a cylinder (noise_3d on a
	# circle) so the equirect X seam wraps cleanly. Hard smoothstep threshold
	# gives flat-shaded cumulus edges that match the game's look. Per-level
	# density/tint via the look table's "cloud" color in _apply_ambience.
	var cn := FastNoiseLite.new()
	cn.seed = 7
	cn.noise_type = FastNoiseLite.TYPE_SIMPLEX
	cn.fractal_type = FastNoiseLite.FRACTAL_FBM
	cn.fractal_octaves = 4
	var cimg := Image.create(512, 256, false, Image.FORMAT_RGBA8)
	for y in 256:
		var v := float(y) / 255.0
		# equirect: y=0 zenith, y~128 horizon. Clouds live in a band above
		# the horizon, thin out at zenith, and vanish below the horizon.
		var lat_fade := clampf(1.0 - absf(v - 0.40) * 3.0, 0.0, 1.0)
		for x in 512:
			var th := float(x) / 512.0 * TAU
			var n := cn.get_noise_3d(cos(th) * 34.0, v * 80.0, sin(th) * 34.0)
			var cov := smoothstep(0.10, 0.36, n) * lat_fade
			cimg.set_pixel(x, y, Color(1, 1, 1, cov))
	sky_mat.sky_cover = ImageTexture.create_from_image(cimg)
	sky_mat.sky_cover_modulate = Color(1, 1, 1, 0.65)
	var sky := Sky.new()
	sky.sky_material = sky_mat
	# Bake radiance once instead of re-filtering every frame — REALTIME
	# re-bakes on any uniform change; QUALITY + 128 is the cheap static path.
	sky.process_mode = Sky.PROCESS_MODE_QUALITY
	sky.radiance_size = Sky.RADIANCE_SIZE_128
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_sky_contribution = 1.0
	env.ambient_light_energy = 0.85
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	# Docs: tonemap_white "must be set to 2.0 or lower on the Mobile renderer
	# to produce bright images" — the default 6.0 was dimming everything.
	env.tonemap_white = 2.0
	# Depth-mode fog (begin/end distances) replaces the old exponential
	# density: artist-controllable falloff, plus sun_scatter for a warm glow
	# toward the sun. Per-level values come from _apply_ambience's look table.
	env.fog_enabled = true
	env.fog_mode = Environment.FOG_MODE_DEPTH
	env.fog_light_color = Color(0.80, 0.84, 0.86)
	env.fog_depth_begin = 50.0
	env.fog_depth_end = 340.0
	env.fog_depth_curve = 1.6
	env.fog_sky_affect = 0.15
	env.fog_sun_scatter = 0.25
	env.fog_height = 14.0
	# Leave this at zero. Godot 4's height fog does NOT depend on distance: every
	# surface below fog_height gets the same fog fraction, cockpit walls and the
	# controllers in your hands included (13% outdoors, over 30% in the Baby
	# Room). Distance haze comes from the depth fog above.
	env.fog_height_density = 0.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	sun = DirectionalLight3D.new()
	sun.rotation = Vector3(deg_to_rad(-38), deg_to_rad(48), 0)
	sun.light_color = Color(1.0, 0.93, 0.80)
	sun.light_energy = 1.25
	# Real-time sun shadows (2026-07-30): the game's own store art has always
	# been captured WITH shadows (tools/store_capture.gd) while the shipped
	# game ran without — contact shadows are what make procedural boxes read
	# as objects in a place. ORTHOGONAL mode draws casters once per frame
	# (PSSM-4 is up to 5 passes); terrain chunks and scatter MultiMeshes all
	# set cast_shadow=OFF already, so the caster set is just vehicles,
	# buildings, and props. Measured budget headroom covers this (~1ms est).
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	sun.directional_shadow_max_distance = 55.0
	sun.directional_shadow_fade_start = 0.85
	sun.shadow_bias = 0.04
	sun.shadow_normal_bias = 2.5
	sun.shadow_blur = 2.0
	sun.shadow_opacity = 0.78
	sun.light_cull_mask = 0xFFFFF & ~2
	add_child(sun)
	# fake GI: a dim upward "bounce" fill from the opposite azimuth
	fill = DirectionalLight3D.new()
	fill.rotation = Vector3(deg_to_rad(-12), deg_to_rad(48 + 180), 0)
	fill.light_color = Color(0.85, 0.75, 0.6)
	fill.light_energy = 0.22
	fill.shadow_enabled = false
	fill.light_cull_mask = 0xFFFFF & ~2
	add_child(fill)
	# glow: mobile renderer supports it in 4.x — emissives (lava, tracers,
	# gauges, muzzle flashes) bloom. Tunable off via tuning.cfg.
	env.glow_enabled = Tune.v("glow_enabled") > 0.5
	env.glow_intensity = Tune.v("glow_intensity")
	env.glow_bloom = 0.06
	env.glow_hdr_threshold = 1.08
	env.glow_blend_mode = Environment.GLOW_BLEND_MODE_ADDITIVE

# Per-level "lighting personality" (2026-07-30 visual-identity pass): every
# level carries a `look` dict in Levels.CONFIGS (sun angle/color, fill,
# ambient, depth-fog range/color, sky ramp, shadow opacity) instead of one
# hardcoded global noon. Time-of-day is applied as a MODIFIER on top of the
# level's look (lower the sun, warm the palette, thicken the fog) rather
# than a wholesale override, so golden hour on the beach and golden hour in
# the castle read differently. Fog is depth-mode (begin/end), not the old
# exponential density — 0.0005 exponential over a 232m arena was ~11% at
# the far rim, i.e. invisible.
func _apply_ambience(menu_mode: bool) -> void:
	if menu_mode:
		env.ambient_light_energy = 0.35
		env.fog_enabled = false
		env.background_mode = Environment.BG_COLOR
		env.background_color = Color(0.02, 0.025, 0.03)
		sun.light_energy = 0.0
	else:
		var look: Dictionary = Levels.current.get("look", {})
		var sun_elev: float = look.get("sun_elev", 26.0)
		var sun_azim: float = look.get("sun_azim", 40.0)
		var sun_col: Color = look.get("sun_col", Color(1.0, 0.94, 0.82))
		var sun_e: float = Levels.current.get("sun_energy", 1.25)
		var fill_e: float = look.get("fill_e", 0.26)
		var fill_col: Color = look.get("fill_col", Color(0.62, 0.70, 0.88))
		var amb_e: float = look.get("amb_e", 0.80)
		var fog_col: Color = look.get("fog_col", Color(0.80, 0.84, 0.86))
		var fog_begin: float = look.get("fog_begin", 50.0)
		var fog_end: float = look.get("fog_end", 340.0)
		var fog_height: float = look.get("fog_height", 14.0)
		var sky_top: Color = look.get("sky_top", Color(0.30, 0.48, 0.72))
		var sky_h: Color = look.get("sky_horizon", Color(0.78, 0.86, 0.90))
		var shadow_op: float = look.get("shadow_opacity", 0.78)
		var vacuum: bool = look.get("vacuum", false)
		if Game.time_of_day == 1:
			# GOLDEN HOUR modifier: drop the sun low, warm everything, pull
			# the fog in, cool the bounce fill (warm/cool split is the cue).
			sun_elev = minf(sun_elev, 9.0)
			sun_azim += 40.0
			sun_col = sun_col.lerp(Color(1.0, 0.62, 0.32), 0.75)
			sun_e *= 0.92
			amb_e *= 0.75
			fog_col = fog_col.lerp(Color(0.9, 0.6, 0.42), 0.65)
			fog_begin *= 0.6
			fog_end *= 0.75
			sky_top = sky_top.lerp(Color(0.30, 0.32, 0.55), 0.6)
			sky_h = sky_h.lerp(Color(0.98, 0.55, 0.32), 0.8)
			fill_e = maxf(fill_e, 0.30)
			fill_col = Color(0.55, 0.45, 0.65)  # cool sky bounce
		elif Game.time_night:
			# moonlight: dark enough that headlights matter
			sun_elev = 42.0
			sun_col = Color(0.65, 0.72, 1.0)
			sun_e = 0.09
			amb_e = 0.10
			fog_col = Color(0.05, 0.06, 0.10)
			sky_top = Color(0.01, 0.015, 0.05)
			sky_h = Color(0.04, 0.05, 0.10)
			fill_e = 0.05
			fill_col = Color(0.3, 0.4, 0.7)
			shadow_op = minf(shadow_op, 0.55)
		env.background_mode = Environment.BG_SKY
		env.ambient_light_energy = amb_e
		# Interior levels (gym, babyroom) skip the sky as an ambient source —
		# flat colored ambient reads as indoor bounce light.
		if look.get("interior", false):
			env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
			env.ambient_light_color = sky_h
		else:
			env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
		env.fog_enabled = not vacuum
		env.fog_light_color = fog_col
		env.fog_depth_begin = fog_begin
		env.fog_depth_end = fog_end
		env.fog_height = fog_height
		env.fog_height_density = look.get("fog_height_density", 0.0)
		sun.rotation = Vector3(deg_to_rad(-sun_elev), deg_to_rad(sun_azim), 0)
		sun.light_color = sun_col
		sun.light_energy = sun_e
		sun.shadow_opacity = 1.0 if vacuum else shadow_op
		_sky_mat.sky_top_color = sky_top
		_sky_mat.sky_horizon_color = sky_h
		# Cloud cover: per-level tint/density, warmed at golden hour, dimmed
		# to silhouettes at night, absent in vacuum/interior levels.
		var cloud: Color = look.get("cloud", Color(1, 1, 1, 0.65))
		if vacuum or look.get("interior", false):
			cloud.a = 0.0
		elif Game.time_of_day == 1:
			cloud = Color(1.0, 0.72, 0.55, cloud.a)
		elif Game.time_night:
			cloud = Color(0.05, 0.06, 0.10, cloud.a * 0.85)
		_sky_mat.sky_cover_modulate = cloud
		_cur_horizon = sky_h
		if fill:
			fill.light_energy = fill_e
			fill.light_color = fill_col
		if Game.mutator == "underwater":
			env.fog_light_color = Color(0.15, 0.4, 0.45)
			env.fog_depth_begin = 2.0
			env.fog_depth_end = 48.0
			env.ambient_light_energy = 0.55
			sun.light_energy *= 0.6
			_cur_horizon = Color(0.15, 0.4, 0.45)
	_set_underwater_audio(Game.mutator == "underwater" and not menu_mode)

# The horizon color the terrain's aerial-perspective haze should agree with.
# Applied to the terrain's ground shader after the terrain is (re)built —
# _apply_ambience runs before Terrain.new() in _start_level, so the value is
# stashed here and pushed by _sync_terrain_horizon().
var _cur_horizon := Color(0.78, 0.86, 0.90)

func _sync_terrain_horizon() -> void:
	if terrain and terrain.ground_mat:
		terrain.ground_mat.set_shader_parameter(
			"horizon_col", Vector3(_cur_horizon.r, _cur_horizon.g, _cur_horizon.b))

var _lp_effect_on := false
func _set_underwater_audio(on: bool) -> void:
	if on == _lp_effect_on:
		return
	_lp_effect_on = on
	if on:
		var lp := AudioEffectLowPassFilter.new()
		lp.cutoff_hz = 850.0
		AudioServer.add_bus_effect(0, lp)
	else:
		for i in range(AudioServer.get_bus_effect_count(0) - 1, -1, -1):
			if AudioServer.get_bus_effect(0, i) is AudioEffectLowPassFilter:
				AudioServer.remove_bus_effect(0, i)

# ---------------------------------------------------------------- rig
func _setup_rig() -> void:
	# --rain (screenshot verification, see the --rain block in _ready())
	# always wants the plain desktop camera, matching every other SHOT_*/
	# --shots capture — a Meta XR Simulator or Quest Link runtime merely
	# being *installed and running* on the dev machine is enough for
	# is_initialized() to report true even with no headset attached, which
	# would otherwise silently switch this capture to XRRig's stereo camera.
	if "--rain" in OS.get_cmdline_user_args():
		rig = DesktopRig.new()
		print("[main] desktop fallback rig (forced by --rain)")
		add_child(rig)
		return
	var xr := XRServer.find_interface("OpenXR")
	if xr and xr.is_initialized():
		get_viewport().use_xr = true
		# REQUIRED for foveation on the Vulkan Mobile renderer (4.7 docs:
		# "vrs_mode must be set to Viewport.VRS_XR to support foveation").
		# Without this line, foveation_level below was likely inert — the
		# fragment-density-map path never engaged. Verify in logcat that
		# foveation actually kicks in on device.
		get_viewport().vrs_mode = Viewport.VRS_XR
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
		if "foveation_level" in xr:
			xr.foveation_level = int(Tune.v("foveation_level"))
			print("[main] foveation_level=", xr.foveation_level)
		rig = XRRig.new()
		print("[main] XR active")
	else:
		rig = DesktopRig.new()
		print("[main] desktop fallback rig")
	# Must keep evaluating input (laser pointer on the pause panel, the
	# menu-button toggle itself) while get_tree().paused freezes everything
	# else — see _on_pause_changed()/Game.toggle_pause().
	rig.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(rig)
	Game.pause_changed.connect(_on_pause_changed)
	Game.ui_visibility_changed.connect(_on_ui_visibility_changed)

# ---------------------------------------------------------------- pause
# Alex: "pause menu still doesn't allow me to do anything because it's
# head-locked. Just make the settings button bring me back to the lobby,
# but only temporarily. If I press the button again I should be back in
# the map, including if all I do is swap a vehicle... We only do a full
# respawn if I change the level."
#
# The original small head-locked panel was unusable — aiming a laser at
# something that moves with your own head every frame is basically
# impossible. This shows the REAL MainMenu (same board the hangar uses),
# pre-selected to the mission's current mode/level/diff/mutator/vehicle,
# positioned at a FIXED world transform computed ONCE (where the player
# was looking when they paused), not re-locked every frame. World/enemies/
# score/wave are frozen (Game.toggle_pause()) but NOT torn down.
#
# Toggling the same button again with no selection just hides this and
# resumes exactly where things were (_on_pause_changed(false), below).
# Picking a vehicle-only change while everything else matches routes to
# _swap_vehicle() (keeps wave/score/terrain); an actual level/mode/diff/
# mutator change routes to the normal full start_game() teardown.
# Right-B toggle (Game.ui_visible) — hides the cockpit HUD (ammo/score/
# plaque/hint labels + gauge needles) for a clean-screenshot / immersion
# option, per Alex's ask alongside the respawn button. Every vehicle's
# CockpitBuilder output stores these under uniform dict keys regardless of
# vehicle type, so one generic pass covers tank/jeep/boat/plane/heli instead
# of touching each vehicle script individually.
func _on_ui_visibility_changed(visible_: bool) -> void:
	_apply_ui_visibility(visible_)

func _apply_ui_visibility(visible_: bool) -> void:
	if not (rig is XRRig) or rig.tank == null or not is_instance_valid(rig.tank):
		return
	var ck: Dictionary = rig.tank.get("cockpit")
	if ck.is_empty():
		return
	for group_key in ["labels", "needles", "lamps"]:
		var group: Dictionary = ck.get(group_key, {})
		for v in group.values():
			if v is Node3D:
				v.visible = visible_

func _on_pause_changed(is_paused: bool) -> void:
	if is_paused:
		_pause_lobby = MainMenu.new()
		_pause_lobby.is_pause_overlay = true
		_pause_lobby.sel_mode = Game.mode
		_pause_lobby.sel_level = Game.level_id
		_pause_lobby.sel_diff = Game.difficulty
		_pause_lobby.sel_mut = Game.mutator
		_pause_lobby.sel_time = Game.time_of_day
		_pause_lobby.sel_endless = Game.endless
		var cur_veh := _current_vehicle_type()
		for i in MainMenu.VEHICLES.size():
			if MainMenu.VEHICLES[i][0] == cur_veh:
				_pause_lobby.sel_vehicle = i
				break
		_pause_lobby.start_requested.connect(_on_paused_start_requested)
		_pause_lobby.join_requested.connect(_on_paused_join_requested)
		_pause_lobby.quit_requested.connect(to_menu, CONNECT_DEFERRED)
		_pause_lobby.running_setup = {"mode": Game.mode, "level": Game.level_id,
			"diff": Game.difficulty, "mut": Game.mutator, "time": _mission_time,
			"endless": Game.endless, "vehicle": cur_veh}
		add_child(_pause_lobby)
		var cam: Node3D = rig.get("camera")
		if cam:
			var fwd := -cam.global_transform.basis.z
			fwd.y = 0
			if fwd.length() < 0.01:
				fwd = Vector3.FORWARD
			fwd = fwd.normalized()
			# Inside the cockpit: at 2.2 m the board sat behind the turret
			# walls. Same angular size, a third of the distance.
			_pause_lobby.global_position = cam.global_position + fwd * PAUSE_DIST - Vector3(0, 0.05, 0)
			# look_at() over Transform3D.looking_at() per this project's own
			# convention — the latter has silently produced identity here
			# before. Target a point FURTHER along the same forward
			# direction so -Z faces away from the player and +Z (the
			# panel's own "front" per MainMenu.pointer()'s plane-normal
			# math) faces back toward them.
			_pause_lobby.look_at(_pause_lobby.global_position + fwd, Vector3.UP)
			_pause_lobby.scale = Vector3.ONE * (PAUSE_DIST / 2.2)
	else:
		_free_pause_lobby()

const PAUSE_DIST := 0.75

func _free_pause_lobby() -> void:
	if _pause_lobby and is_instance_valid(_pause_lobby):
		_pause_lobby.queue_free()
	_pause_lobby = null

func _on_paused_start_requested(mode: int, level_id: String, diff: int, mutator := "") -> void:
	var same_level := level_id == "endless" if Game.endless else level_id == Game.level_id
	var same_mission := mode == Game.mode and same_level \
		and diff == Game.difficulty and mutator == Game.mutator \
		and Game.time_of_day == _mission_time
	Game.set_paused(false)
	if NetManager.client and mode == Game.mode and same_level \
			and diff == Game.difficulty and mutator == Game.mutator:
		# guest: the battlefield is the host's; vehicle (versus) and time of
		# day are ours, and rebuilding our copy keeps the connection
		if (mode == Game.Mode.VERSUS and Game.vehicle != _current_vehicle_type()) \
				or Game.time_of_day != _mission_time:
			start_game()
	elif same_mission:
		# co-op is one shared tank: nothing to swap, and the swap path would
		# restart the host's run
		if mode != Game.Mode.COOP:
			_swap_vehicle(Game.vehicle)
	else:
		_on_start_requested(mode, level_id, diff, mutator)

func _current_vehicle_type() -> String:
	if Game.player_mode == Game.PlayerMode.ON_FOOT:
		return "runner"
	if plane and is_instance_valid(plane):
		return "biplane" if plane.biplane else "plane"
	if current_vehicle is PlayerAlt.Heli:
		return "heli"
	if current_vehicle is PlayerBoat:
		return "boat"
	if current_vehicle is PlayerJeep:
		return "jeep"
	return "tank"

# Rebuilds just the vehicle (mirrors start_game()'s vehicle-construction
# match block — keep the two in sync) while keeping terrain/world/
# enemy_manager/wave/score untouched. Falls back to a full start_game()
# for combinations this hasn't been exercised against (multiplayer,
# sphere-world, the debug kitchen-sink level) rather than risk a
# half-correct in-place swap there.
func _swap_vehicle(new_veh: String) -> void:
	if new_veh == _current_vehicle_type():
		return
	if Game.mode != Game.Mode.SOLO or Levels.current.get("sphere_world", false) \
			or Levels.current.get("debug_kitchen_sink", false):
		start_game()
		return
	if rig is XRRig and rig.on_foot_body and is_instance_valid(rig.on_foot_body):
		rig.on_foot_body.queue_free()
		rig.on_foot_body = null
	# Every player vehicle goes, not just the current one: after a hatch exit or
	# a bail-out the empty vehicle is still in the level. (The rig may be sitting
	# in one; it is moved to the new seat before the deferred free happens.)
	for c in world.get_children():
		if c.is_in_group("player"):
			c.queue_free()
	current_vehicle = null
	player = null
	plane = null
	var vehicle: CharacterBody3D
	var on_foot := false
	match new_veh:
		"plane", "biplane":
			plane = PlayerPlane.new(terrain, projectiles, fx)
			plane.biplane = new_veh == "biplane"
			vehicle = plane
		"heli":
			vehicle = PlayerAlt.Heli.new(terrain, projectiles, fx)
		"runner":
			if rig is XRRig:
				on_foot = true
				vehicle = OnFootBody.new(terrain, projectiles, fx)
				rig.call("set_on_foot_body", vehicle)
			else:
				push_warning("[main] \"runner\" selected without an active XR rig — falling back to tank")
				player = PlayerTank.new(terrain, projectiles, fx)
				vehicle = player
		"jeep":
			vehicle = PlayerJeep.new(terrain, projectiles, fx)
		"boat":
			vehicle = PlayerBoat.new(terrain, projectiles, fx)
		_:
			player = PlayerTank.new(terrain, projectiles, fx)
			vehicle = player
	if on_foot:
		var dismount := Transform3D()
		dismount.origin = Vector3(terrain.spawn.x, 0, terrain.spawn.y)
		dismount.origin.y = terrain.height(dismount.origin.x, dismount.origin.z) + 0.1
		rig.call("enter_on_foot", world, dismount)
	else:
		world.add_child(vehicle)
		current_vehicle = vehicle
	projectiles.cam = rig.get("camera")
	_retarget_player(world, vehicle)
	if not on_foot:
		rig.call("attach_to_vehicle", vehicle)
		_auto_start_if_third_person(vehicle)
		_apply_ui_visibility(Game.ui_visible)   # a fresh cockpit defaults to labels on
	Game.vehicle = new_veh

# Enemies, NPCs, the spawner and the weather each hold the vehicle they were
# built with in `player`. Re-point all of them or they chase a freed node.
func _retarget_player(node: Node, target: Node3D) -> void:
	if node == rig:
		return
	if "player" in node:
		node.set("player", target)
	for c in node.get_children():
		_retarget_player(c, target)

# ---------------------------------------------------------------- splash
# First-launch splash held in front of whichever rig _setup_rig() built.
# Reuses to_menu_anchor() (same call the real hangar/menu uses) so the panel
# sits as a proper world-space board the XR camera looks at, not a flat 2D
# overlay that would read as broken in stereo. There's no heavy resource to
# ResourceLoader-thread-load here — autoloads and the hangar/menu build are
# all synchronous procedural GDScript — so this only needs to hold a minimum
# visible duration, same ambience the hangar uses (dark, no sun) applied
# early so the splash and the menu it hands off to don't visibly pop.
func _show_splash() -> void:
	_apply_ambience(true)
	var splash := Splash.new()
	splash.position = Vector3(0, 1.5, -1.9)
	add_child(splash)
	rig.call("to_menu_anchor", splash)
	splash.finished.connect(func():
		splash.queue_free()
		to_menu(), CONNECT_ONE_SHOT)

# ---------------------------------------------------------------- menu state
func to_menu() -> void:
	# Defensive: quitting to the hangar from a paused mission must not leave
	# the hangar itself frozen — toggle_pause()/set_paused() both no-op once
	# Game.state flips below, so clear these directly instead.
	Game.submit_record()
	Game.run_key = ""
	Game.paused = false
	get_tree().paused = false
	_free_pause_lobby()
	_mission_serial += 1
	Game.state = Game.GState.MENU
	NetManager.leave()
	_clear_world()
	_apply_ambience(true)
	hangar = Node3D.new()
	add_child(hangar)
	# floor disc + overhead lamp pool
	var floor_mi := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = 9.0
	cm.bottom_radius = 9.0
	cm.height = 0.1
	cm.radial_segments = 24
	floor_mi.mesh = cm
	var fm := StandardMaterial3D.new()
	fm.albedo_color = Color(0.12, 0.13, 0.13)
	fm.roughness = 0.8
	floor_mi.mesh.material = fm
	floor_mi.position.y = -0.05
	hangar.add_child(floor_mi)
	var lamp := SpotLight3D.new()
	lamp.position = Vector3(0, 6, 0)
	lamp.rotation.x = -PI / 2
	lamp.spot_range = 12.0
	lamp.spot_angle = 50.0
	lamp.light_energy = 3.0
	lamp.shadow_enabled = false
	hangar.add_child(lamp)
	# hangar sun for the time-of-day preview (energy/color set in
	# _apply_hangar_tod; the spot lamp above stays the "workshop" key light)
	_hangar_lamp = lamp
	_hangar_sun = DirectionalLight3D.new()
	_hangar_sun.rotation_degrees = Vector3(-38, 32, 0)
	_hangar_sun.shadow_enabled = false
	hangar.add_child(_hangar_sun)
	# the menu board
	menu = MainMenu.new()
	menu.apply_setup(Game.last_setup)
	menu.position = Vector3(0, 1.5, -1.9)
	hangar.add_child(menu)
	menu.start_requested.connect(_on_start_requested)
	menu.join_requested.connect(_on_join_requested)
	# live previews: vehicle turntable, level diorama, hangar TOD lighting
	# (Alex: "when I'm changing the vehicle selection I should see the
	# vehicle on the right change", "like a site model", "changing time of
	# day should change the look of the lobby")
	menu.vehicle_changed.connect(_display_vehicle)
	menu.level_changed.connect(_display_level)
	menu.time_changed.connect(_apply_hangar_tod)
	_build_preview_env()
	_display_vehicle(MainMenu.VEHICLES[menu.sel_vehicle][0])
	_diorama_id = ""
	_display_level(menu.sel_level if not menu.sel_endless else "outdoor")
	_apply_hangar_tod(menu.sel_time)
	rig.call("to_menu_anchor", hangar)

# ---- hangar live previews ------------------------------------------------
var _disp_root: Node3D
var _disp_terrain: Terrain
var _disp_fx: FxPool
var _disp_proj: Projectiles
var _diorama_root: Node3D
var _diorama_id := ""
var _hangar_lamp: SpotLight3D
var _hangar_sun: DirectionalLight3D

func _build_preview_env() -> void:
	# hidden flat terrain + fx/projectile pools: the real Player* classes
	# demand them at _init, and building the REAL vehicle beats maintaining
	# a parallel set of preview meshes that would drift out of date
	_disp_terrain = Terrain.new({
		"rolling": 0.0, "dunes": false, "pond": false, "coast": false,
		"flatten": [[Vector2.ZERO, 50.0, 0.0]],
		"village": {}, "city": {}, "castle": {}, "mud": [],
		"arena_radius": 55.0, "spawn": Vector2.ZERO, "spawn_h": 0.0,
		"tint": Color(1, 1, 1),
		"no_collision": true, "quad_div": 8,
	})
	_disp_terrain.visible = false
	hangar.add_child(_disp_terrain)
	_disp_fx = FxPool.new()
	hangar.add_child(_disp_fx)
	_disp_proj = Projectiles.new(_disp_terrain, _disp_fx)
	hangar.add_child(_disp_proj)
	_disp_root = Node3D.new()
	# right + back + scaled: full-size tank at x2.8 clipped straight through
	# the menu board (live report). 0.6 scale keeps every vehicle inside the
	# lamp pool and clear of the board's right edge.
	_disp_root.position = Vector3(4.6, 0, -4.4)
	_disp_root.rotation.y = deg_to_rad(35)
	_disp_root.scale = Vector3(0.6, 0.6, 0.6)
	hangar.add_child(_disp_root)
	# slow turntable
	var tw := _disp_root.create_tween().set_loops()
	tw.tween_property(_disp_root, "rotation:y", deg_to_rad(35.0 + 360.0), 16.0) 		.from(deg_to_rad(35.0))

func _display_vehicle(vid: String) -> void:
	if _disp_root == null or not is_instance_valid(_disp_root):
		return
	for c in _disp_root.get_children():
		c.queue_free()
	var v: Node3D
	match vid:
		"plane", "biplane":
			var pl := PlayerPlane.new(_disp_terrain, _disp_proj, _disp_fx)
			pl.biplane = vid == "biplane"
			v = pl
		"heli":
			v = PlayerAlt.Heli.new(_disp_terrain, _disp_proj, _disp_fx)
		"jeep":
			v = PlayerJeep.new(_disp_terrain, _disp_proj, _disp_fx)
		"boat":
			v = PlayerBoat.new(_disp_terrain, _disp_proj, _disp_fx)
		"runner":
			var av := AvatarRig.new()
			av.configure(AvatarRig.Mode.ON_FOOT, Color(0.30, 0.55, 0.90))
			v = av
		_:
			v = PlayerTank.new(_disp_terrain, _disp_proj, _disp_fx)
	# set_physics_process(false) before add_child is undone at READY, which let
	# the preview plane fall and explode in the hangar. Disabling survives it.
	v.process_mode = Node.PROCESS_MODE_DISABLED
	_disp_root.add_child(v)
	# position AFTER add_child and AFTER the vehicle's own _ready/_respawn
	# (both clobber transforms — see store_capture.gd's identical gotcha),
	# and mute any engine/idle loops the class auto-starts
	(func() -> void:
		if is_instance_valid(v):
			v.position = Vector3.ZERO
			v.rotation = Vector3.ZERO
			_silence_audio(v)).call_deferred()

func _silence_audio(n: Node) -> void:
	if n is AudioStreamPlayer3D or n is AudioStreamPlayer:
		n.stop()
		n.autoplay = false
	for c in n.get_children():
		_silence_audio(c)

func _display_level(id: String) -> void:
	if hangar == null or _diorama_id == id:
		return
	_diorama_id = id
	if _diorama_root and is_instance_valid(_diorama_root):
		_diorama_root.queue_free()
	_diorama_root = Node3D.new()
	_diorama_root.position = Vector3(-2.35, 0.95, -2.6)
	hangar.add_child(_diorama_root)
	var ped := MeshInstance3D.new()
	var pm := CylinderMesh.new()
	pm.top_radius = 1.05
	pm.bottom_radius = 1.2
	pm.height = 0.9
	var pmat := StandardMaterial3D.new()
	pmat.albedo_color = Color(0.16, 0.17, 0.18)
	pm.material = pmat
	ped.mesh = pm
	ped.position.y = -0.5
	_diorama_root.add_child(ped)
	# scaled-down REAL terrain build of the selected level ("site model")
	var dcfg := Levels.get_config(id).duplicate()
	dcfg["no_collision"] = true   # scenery — full trimesh colliders tanked lobby fps
	dcfg["quad_div"] = 4          # site-model LOD; the full grid is mission-grade
	var t := Terrain.new(dcfg)
	# Scale against Terrain.HALF (the fixed 512m mesh half-size every level
	# shares), NOT arena_radius (a per-level gameplay/spawn-ring radius with
	# no relation to the mesh's actual extent). Levels with a small
	# arena_radius (gym 105, volcano 108, babyroom 112, moon 110, debug 130,
	# island 128) still build the same full-size rim-mountain terrain —
	# scaling by arena_radius blew their rim ring out to 2x the pedestal
	# radius, burying the model in mountain wall. outdoor/city/town/mudpit/
	# beach/castle "looked right" only by coincidence: their unset
	# arena_radius happens to default to ~HALF.
	var sc := 0.95 / Terrain.HALF
	t.scale = Vector3(sc, sc * 2.0, sc)  # slight vertical exaggeration reads better at this size
	_diorama_root.add_child(t)

func _apply_hangar_tod(t: int) -> void:
	if _hangar_sun == null or not is_instance_valid(_hangar_sun):
		return
	match t:
		1:  # golden hour
			_hangar_sun.light_energy = 0.7
			_hangar_sun.light_color = Color(1.0, 0.72, 0.45)
			_hangar_sun.rotation_degrees = Vector3(-14, 55, 0)
			env.ambient_light_energy = 0.4
			env.ambient_light_color = Color(0.75, 0.6, 0.5)
			env.background_color = Color(0.10, 0.05, 0.035)
			_hangar_lamp.light_energy = 2.2
		2:  # night
			_hangar_sun.light_energy = 0.06
			_hangar_sun.light_color = Color(0.55, 0.65, 1.0)
			_hangar_sun.rotation_degrees = Vector3(-55, 20, 0)
			env.ambient_light_energy = 0.14
			env.ambient_light_color = Color(0.5, 0.55, 0.8)
			env.background_color = Color(0.005, 0.008, 0.015)
			_hangar_lamp.light_energy = 3.6
		_:  # day
			_hangar_sun.light_energy = 0.55
			_hangar_sun.light_color = Color(1.0, 0.97, 0.9)
			_hangar_sun.rotation_degrees = Vector3(-38, 32, 0)
			env.ambient_light_energy = 0.45
			env.ambient_light_color = Color(0.7, 0.72, 0.75)
			env.background_color = Color(0.03, 0.04, 0.05)
			_hangar_lamp.light_energy = 3.0

func _on_start_requested(mode: int, level_id: String, diff: int, mutator := "") -> void:
	Game.mode = mode
	Game.endless = level_id == "endless"
	if Game.endless:
		var tour := Levels.tour_levels()
		level_id = tour[Game.rng.randi() % tour.size()]
		if mode == Game.Mode.COOP or mode == Game.Mode.VERSUS:
			Game.endless = false   # multiplayer shares one concrete level
	Game.level_id = level_id
	Game.difficulty = diff
	Game.mutator = mutator
	match mode:
		Game.Mode.COOP, Game.Mode.VERSUS:
			if NetManager.hosting:
				# already hosting: change the mission under the guest instead of
				# hosting afresh, which disconnected them
				NetManager.host_change_session(mode, level_id, diff, mutator)
				return
			NetManager.host()
		_:
			# going solo ends the session (and cancels a JOIN still searching)
			NetManager.leave()
	start_game()

func _on_join_requested() -> void:
	_adopt_join_choices(menu)
	_join()

func _on_paused_join_requested() -> void:
	# Joining replaces this mission, so go to the hangar and show the search
	# there (the pause board disappears as soon as the game unpauses).
	_adopt_join_choices(_pause_lobby)
	to_menu()
	_join()

# What the player picked on the board when pressing JOIN: their own vehicle
# and time of day, plus the mission to host if it turns out nobody else is.
func _adopt_join_choices(board: MainMenu) -> void:
	Game.vehicle = MainMenu.VEHICLES[board.sel_vehicle][0]
	Game.time_of_day = board.sel_time
	Game.mode = Game.Mode.VERSUS if board.sel_mode == Game.Mode.VERSUS else Game.Mode.COOP
	Game.level_id = board.sel_level
	Game.difficulty = board.sel_diff
	Game.mutator = board.sel_mut

func _join() -> void:
	# Connected once for the app's life: a lambda per press stacked up, so the
	# Nth JOIN built the level N times and wrote to boards already freed.
	if not NetManager.join_found.is_connected(_on_join_found):
		NetManager.join_found.connect(_on_join_found)
	NetManager.search()
	_on_net_status("Searching for a host on this Wi-Fi...")

func _on_join_found(cfg: Dictionary) -> void:
	Game.endless = false
	Game.mode = cfg.mode
	Game.level_id = cfg.level
	Game.difficulty = cfg.diff
	Game.mutator = cfg.get("mutator", "")
	start_game()

func _on_net_status(txt: String) -> void:
	if menu and is_instance_valid(menu):
		menu.set_status(txt)
	elif Game.state == Game.GState.PLAYING:
		hud.notify(txt)     # no board in front of the player mid-mission

# endless mode: after a few cleared waves, pack up and fight somewhere new.
# Score/hp/wave ride along via Game.travel_carry (consumed in Game.restart).
func endless_travel() -> void:
	var choices := Levels.tour_levels().filter(func(id: String) -> bool: return id != Game.level_id)
	Game.level_id = choices[Game.rng.randi() % choices.size()]
	Game.time_of_day = Game.rng.randi() % 3
	Game.travel_carry = {"score": Game.score, "hp": Game.hp, "wave": Game.wave}
	Sfx.vo("vo_travel", 3, 1.0)
	start_game()
	# arriving mid-tour: engine already hot, no start-ritual tutorial again
	var v: Node3D = player if is_instance_valid(player) else (plane if is_instance_valid(plane) else null)
	if v and v.has_method("quick_start"):
		v.call("quick_start")
		v.set("_hint_stage", 8)

# ---------------------------------------------------------------- game state
func start_game() -> void:
	if hangar:
		hangar.queue_free()
		hangar = null
		menu = null
	_clear_world()
	_mission_serial += 1
	_mission_time = Game.time_of_day
	Game.remember_setup()
	# headlights and gunfire noise belong to the previous tank
	Game.player_lights = false
	Game.noise_t = 0.0
	if rig is XRRig:
		rig.reset_unlocks()
	Game.restart()
	Game.run_key = "endless" if Game.endless else Game.level_id
	Game.state = Game.GState.PLAYING
	EventLog.log_event("level_start", {"mode": Game.mode, "level": Game.level_id,
		"vehicle": Game.vehicle, "diff": Game.difficulty, "mutator": Game.mutator})
	Levels.current = Levels.get_config(Game.level_id)
	_apply_ambience(false)
	world = Node3D.new()
	add_child(world)
	terrain = Terrain.new(Levels.current)
	world.add_child(terrain)
	_sync_terrain_horizon()
	world.add_child(WorldDressing.new(terrain))
	fx = FxPool.new()
	world.add_child(fx)
	projectiles = Projectiles.new(terrain, fx)
	world.add_child(projectiles)
	NetManager.projectiles = projectiles
	NetManager.fx = fx
	var veh := Game.vehicle
	if Game.mode == Game.Mode.COOP:
		# Co-op is tank-only ON PURPOSE, not a dropped selection: it's one
		# shared tank (host drives, client is the turret gunner puppet) —
		# jeep/boat have no multi-seat driver/gunner infrastructure, and plane
		# has no second control surface at all. Force tank until that
		# infrastructure exists for more vehicles.
		if veh != "tank":
			push_warning("[main] %s not supported in co-op yet — using tank" % veh)
		veh = "tank"
	elif Game.mode == Game.Mode.VERSUS:
		# Versus is one-vehicle-per-peer (no shared driver/gunner seat), so it
		# supports whichever vehicle exposes get_aim_yaw_pitch() -- currently
		# tank/jeep/boat/plane (see net.gd's RemoteVehicle). Heli/runner/
		# biplane don't have a versus replica type yet.
		if veh not in ["tank", "jeep", "boat", "plane"]:
			push_warning("[main] %s not supported in versus yet — using tank" % veh)
			veh = "tank"
	if Game.mode == Game.Mode.PLANE:
		veh = "plane"  # legacy path
	# Sphere-world bonus level: the whole point is walking around the
	# floating planet, so solo XR players go on-foot regardless of vehicle
	# selection (multiplayer/desktop keep their vehicle — the moon hangs
	# overhead as scenery for them; DesktopRig has no on-foot equivalent).
	if Levels.current.has("sphere_world") and Game.mode == Game.Mode.SOLO and rig is XRRig:
		veh = "runner"
	var vehicle: CharacterBody3D
	var on_foot := false
	match veh:
		"plane", "biplane":
			plane = PlayerPlane.new(terrain, projectiles, fx)
			plane.biplane = veh == "biplane"
			vehicle = plane
		"heli":
			vehicle = PlayerAlt.Heli.new(terrain, projectiles, fx)
		"runner":
			if rig is XRRig:
				on_foot = true
				vehicle = OnFootBody.new(terrain, projectiles, fx)
				rig.call("set_on_foot_body", vehicle)
			else:
				# on-foot mode needs a real XROrigin3D (XRToolsPlayerBody's
				# hard requirement) — DesktopRig has no equivalent, so fall
				# back to the tank instead of calling a method it lacks.
				push_warning("[main] \"runner\" selected without an active XR rig — falling back to tank")
				player = PlayerTank.new(terrain, projectiles, fx)
				vehicle = player
		"jeep":
			vehicle = PlayerJeep.new(terrain, projectiles, fx)
		"boat":
			vehicle = PlayerBoat.new(terrain, projectiles, fx)
		_:
			player = PlayerTank.new(terrain, projectiles, fx)
			vehicle = player
	if on_foot:
		var dismount := Transform3D()
		dismount.origin = Vector3(terrain.spawn.x, 0, terrain.spawn.y)
		dismount.origin.y = terrain.height(dismount.origin.x, dismount.origin.z) + 0.1
		if Levels.current.has("sphere_world"):
			# start standing on top of the planet, not on the plain below
			var sw: Dictionary = Levels.current["sphere_world"]
			dismount.origin = Vector3(terrain.spawn.x, float(sw["height"]) + float(sw["radius"]) + 0.3, terrain.spawn.y)
		rig.call("enter_on_foot", world, dismount)
	else:
		world.add_child(vehicle)
		current_vehicle = vehicle
	projectiles.cam = rig.get("camera")
	var enemy_manager: EnemyManager = null
	if Game.mode == Game.Mode.COOP and NetManager.is_client():
		world.add_child(NetManager.make_replica_pool(terrain))
	elif not Levels.current.get("no_waves", false):
		enemy_manager = EnemyManager.new(terrain, projectiles, fx, vehicle)
		world.add_child(enemy_manager)
	if Game.mode == Game.Mode.VERSUS:
		# `vehicle` (not `player`) -- `player` is only ever assigned in the tank
		# branch of the match above, so it's null for jeep/boat/plane versus.
		NetManager.setup_versus(world, terrain, projectiles, fx, vehicle)
	elif Game.mode == Game.Mode.COOP:
		NetManager.setup_coop(player)
	if not on_foot:
		# show_establishing_shot=true here specifically -- this is the
		# "entering a fresh level" path. _swap_vehicle()/enter_vehicle()'s
		# own attach_to_vehicle() calls deliberately don't pass this; a
		# mid-mission vehicle swap or re-entry isn't "starting a level."
		rig.call("attach_to_vehicle", vehicle, true)
		_auto_start_if_third_person(vehicle)
	_spawn_on_foot_pickables()
	if Levels.current.has("sphere_world"):
		_build_sphere_world(Levels.current["sphere_world"])
	if Levels.current.get("debug_kitchen_sink", false) and enemy_manager:
		_spawn_debug_kitchen_sink(enemy_manager, vehicle)
	# the supporting cast
	Npc.CabbageMan.spawn(world, terrain, vehicle)
	if Levels.current.get("trees", 0) >= 100:
		Npc.Creeper.maybe_spawn(world, terrain, vehicle)
	if Levels.current.get("baby", false):
		Npc.GiantBaby.spawn(world, terrain, vehicle)
	if Levels.current.has("ambient_loop"):
		var amb := AudioStreamPlayer.new()
		amb.stream = Sfx.streams.get(Levels.current["ambient_loop"])
		amb.volume_db = -14.0
		amb.autoplay = true
		world.add_child(amb)
	# weather + sky events follow whichever vehicle we're in
	world.add_child(Weather.new(terrain, fx, vehicle, env, sun))
	if Game.mutator == "underwater":
		var bub := AudioStreamPlayer.new()
		bub.stream = Sfx.streams.get("bubbles_loop")
		bub.volume_db = -14.0
		bub.autoplay = true
		world.add_child(bub)
	world.add_child(HitFeedback.new(self))
	Sfx.music_game()
	_apply_ui_visibility(Game.ui_visible)   # a new cockpit must honor a hidden HUD
	var serial := _mission_serial
	get_tree().create_timer(2.5).timeout.connect(func():
		if serial == _mission_serial:
			_start_vo())

func _start_vo() -> void:
	if Game.state != Game.GState.PLAYING:
		return
	var lv := {"gym": "vo_gym", "beach": "vo_beach", "island": "vo_island",
		"volcano": "vo_volcano", "babyroom": "vo_babyroom"}
	if lv.has(Game.level_id):
		Sfx.vo(lv[Game.level_id], 2, 60.0)
	if Game.time_night:
		Sfx.vo("vo_night", 2, 60.0)
	var mv := {"lowg": "vo_lowg", "underwater": "vo_underwater",
		"balloon": "vo_balloon", "paintball": "vo_paintball"}
	if mv.has(Game.mutator):
		Sfx.vo(mv[Game.mutator], 1, 60.0)

# ---------------------------------------------------------------- on-foot exit/re-entry
# Mid-mission hatch-lever flow: the vehicle keeps running (nothing in
# PlayerTank/Heli/Boat/OnFootBody's own _physics_process gates on rig
# attachment) — enemies can still shoot it, no AI-driver feature, explicitly
# out of scope. Only meaningful under a real XRRig (on-foot mode needs an
# XROrigin3D ancestor for XRToolsPlayerBody); DesktopRig has no equivalent.
# Scatter the three item-gated on-foot abilities near spawn so they're
# discoverable whether the player starts as "runner" or exits a vehicle
# mid-mission. Placement is deliberately simple (fixed offsets from spawn,
# not a per-level design pass) — the plan doesn't specify level integration
# beyond "pick up each of the three pickables and confirm the gated ability".
func _spawn_on_foot_pickables() -> void:
	var offsets := [
		["grapple_hook", Vector2(6.0, 4.0)],
		["climbing_gloves", Vector2(-6.0, 4.0)],
		["energy_drink", Vector2(0.0, 8.0)],
		["pistol", Vector2(4.0, -4.0)],
		["cabbage_grenade", Vector2(-4.0, -4.0)],
		["coffee", Vector2(-2.0, 8.0)],
		["threefer", Vector2(8.0, 0.0)],
		["lil_howie", Vector2(-8.0, 0.0)],
		["slaw_blaster", Vector2(0.0, -8.0)],
	]
	for entry in offsets:
		var pos: Vector2 = terrain.spawn + (entry[1] as Vector2)
		var prop: RigidBody3D
		match entry[0]:
			"grapple_hook":
				prop = GrappleHookPickable.new()
			"climbing_gloves":
				prop = ClimbingGlovesPickable.new()
			"pistol":
				prop = PistolPickable.new()
			"cabbage_grenade":
				prop = CabbageGrenadePickable.new()
			"coffee":
				prop = CoffeePickable.new()
			"threefer":
				prop = ThreeFerPickable.new()
			"lil_howie":
				prop = LilHowiePickable.new()
			"slaw_blaster":
				prop = SlawBlasterPickable.new()
			_:
				prop = EnergyDrinkPickable.new()
		world.add_child(prop)
		prop.global_position = Vector3(pos.x, terrain.height(pos.x, pos.y) + 0.15, pos.y)

# "DEBUG: KITCHEN SINK" level (Levels.CONFIGS["debug"]) — one of every enemy
# type at close range, all immediately within detect_range_day (150m) so
# they engage right away, for smoke-testing that every 3D model/AI/vehicle
# type still works after a change without waiting through wave escalation
# or traveling far. NPCs and the three on-foot pickables are already spawned
# Sphere-gravity bonus level ("moon"). Same mechanic as godot-xr-tools'
# sphere-world demo, confirmed working on Quest 3S in the 2026-07-03
# isolation test: a point-gravity Area3D with SPACE_OVERRIDE_REPLACE makes
# PhysicsServer report gravity toward the planet center, and
# XRToolsPlayerBody natively re-derives its up vector from total_gravity
# every frame — no custom character code needed. Walk all the way around
# the planet; step off the gravity well and you fall to the plain below
# (re-enter by grappling/climbing back up the rocks, or just enjoy the
# drop — it's a bonus level).
func _build_sphere_world(sw: Dictionary) -> void:
	var r := float(sw["radius"])
	var center := Vector3(terrain.spawn.x, float(sw["height"]), terrain.spawn.y)
	# planet body: built-in SphereMesh (Godot's own primitive — winding
	# guaranteed) + matching collider
	var body := StaticBody3D.new()
	body.collision_layer = 1
	body.collision_mask = 0
	var shape := CollisionShape3D.new()
	var ss := SphereShape3D.new()
	ss.radius = r
	shape.shape = ss
	body.add_child(shape)
	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = r
	sm.height = r * 2.0
	sm.radial_segments = 32
	sm.rings = 16
	mi.mesh = sm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.62, 0.62, 0.66)
	mat.roughness = 0.95
	mi.set_surface_override_material(0, mat)
	body.add_child(mi)
	body.position = center
	world.add_child(body)
	# surface crates — landmarks so walking "around the world" reads clearly
	# (MeshKit boxes, oriented so local up = radial out from the center)
	var st := MeshKit.begin()
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	for i in 10:
		var dir := Vector3(rng.randf_range(-1, 1), rng.randf_range(-1, 1), rng.randf_range(-1, 1)).normalized()
		var up := dir
		var tangent := up.cross(Vector3.RIGHT if absf(up.dot(Vector3.RIGHT)) < 0.9 else Vector3.FORWARD).normalized()
		var basis := Basis(up.cross(tangent), up, tangent).orthonormalized()
		var s := rng.randf_range(0.5, 1.1)
		MeshKit.box(st, Transform3D(basis, dir * (r + s * 0.5)), Vector3(s, s, s), Color(0.45, 0.42, 0.38))
	var crates := MeshInstance3D.new()
	crates.mesh = MeshKit.commit(st, MeshKit.mat_vcol(0.9))
	crates.position = center
	world.add_child(crates)
	# the gravity well — REPLACE so the planet's pull owns this volume
	var grav := Area3D.new()
	grav.gravity_space_override = Area3D.SPACE_OVERRIDE_REPLACE
	grav.gravity_point = true
	grav.gravity_point_center = Vector3.ZERO   # local to the area = planet center
	grav.gravity = 9.8
	var gshape := CollisionShape3D.new()
	var gs := SphereShape3D.new()
	gs.radius = r * 2.2
	gshape.shape = gs
	grav.add_child(gshape)
	grav.position = center
	world.add_child(grav)
	print("[moon] sphere world built: r=%.1f center=%s" % [r, center])

# unconditionally by start_game() regardless of level, so nothing extra is
# needed for those here.
func _spawn_debug_kitchen_sink(enemy_manager: EnemyManager, vehicle: Node3D) -> void:
	var et := EnemyTank.new(terrain, projectiles, fx, vehicle)
	enemy_manager.add_child(et)
	et.global_position = Vector3(28.0, terrain.height(28.0, 15.0) + 0.04, 15.0)

	var jeep := EnemyLight.Jeep.new(terrain, projectiles, fx, vehicle)
	enemy_manager.add_child(jeep)
	jeep.global_position = Vector3(-28.0, terrain.height(-28.0, 15.0) + 0.05, 15.0)

	for k in 3:
		var g := EnemyLight.Gunner.new(terrain, projectiles, vehicle)
		enemy_manager.add_child(g)
		var off := Vector3(Game.rng.randf_range(-4, 4), 0, Game.rng.randf_range(-4, 4))
		g.global_position = Vector3(0.0, 0, -30.0) + off
		g.global_position.y = terrain.height(g.global_position.x, g.global_position.z) + 0.05

	var mortar := EnemyLight.Mortar.new(terrain, projectiles, fx, vehicle)
	enemy_manager.add_child(mortar)
	mortar.global_position = Vector3(40.0, terrain.height(40.0, 20.0) + 0.1, 20.0)

	var plane := EnemyPlane.new(terrain, projectiles, fx, vehicle)
	enemy_manager.add_child(plane)
	plane.global_position = Vector3(60.0, 55.0, -40.0)

	if Levels.current.get("ships", 0) > 0:
		var ship := EnemyShip.new(terrain, projectiles, fx, vehicle)
		enemy_manager.add_child(ship)
		ship.global_position = _ring_pos_from(terrain, 60.0, 90.0, true)

# Same water-seeking search EnemyManager._ring_pos() uses, factored out so
# the debug spawner doesn't need an EnemyManager instance just for this.
func _ring_pos_from(t: Terrain, r_min: float, r_max: float, want_water: bool) -> Vector3:
	var pos := Vector3.ZERO
	for i in 40:
		var a := Game.rng.randf() * TAU
		var r := Game.rng.randf_range(r_min, r_max)
		pos = Vector3(cos(a) * r, 0, sin(a) * r)
		var h := t.height(pos.x, pos.z)
		if want_water and h < -1.8:
			break
	pos.y = -0.8 if want_water else t.height(pos.x, pos.z) + 0.1
	return pos

func exit_vehicle() -> void:
	if not (rig is XRRig) or current_vehicle == null or not is_instance_valid(current_vehicle):
		return
	if Game.player_mode != Game.PlayerMode.SEATED:
		return
	var v := current_vehicle
	print("[vehicle] exiting ", v.name)
	_release_controls(v)
	var side: float = 2.6 if v is PlayerTank else (1.8 if v is PlayerJeep else 2.3)
	var dismount_pos: Vector3 = terrain.clamp_to_arena(
		v.global_position - v.global_transform.basis.x.normalized() * side)
	dismount_pos.y = terrain.height(dismount_pos.x, dismount_pos.z) + 0.1
	dismount_pos = _clear_spot(dismount_pos)
	var dismount := Transform3D(v.global_transform.basis.orthonormalized(), dismount_pos)
	if rig.on_foot_body == null or not is_instance_valid(rig.on_foot_body):
		rig.call("set_on_foot_body", OnFootBody.new(terrain, projectiles, fx))
	rig.call("enter_on_foot", world, dismount)
	_retarget_player(world, rig.on_foot_body)   # they hunt the crew, not the empty hull
	# climbing-out clank + boots-hit-ground thud, with a haptic pulse on both
	# hands so the transition reads physically, not just as a scene cut
	Sfx.play_at("switch", v.global_position, -2.0, 0.85)
	Sfx.play_at("thud", dismount_pos, 0.0, 0.9)
	rig.hand_l.pulse(0.35, 0.12)
	rig.hand_r.pulse(0.35, 0.12)

# Nothing the player was holding may stay latched on the vehicle they just left.
# Stepping or parachuting into a wall leaves the walking body shoved away from
# the player's head (or under the map), so take the nearest open ground.
func _clear_spot(pos: Vector3) -> Vector3:
	var capsule := CapsuleShape3D.new()
	capsule.radius = 0.5
	capsule.height = 1.5
	var query := PhysicsShapeQueryParameters3D.new()
	query.shape = capsule
	query.collision_mask = 1    # static world
	var space := get_world_3d().direct_space_state
	for ring in 9:
		for i in (1 if ring == 0 else 8):
			var p := pos
			if ring > 0:
				var a := TAU * float(i) / 8.0
				p = terrain.clamp_to_arena(pos + Vector3(cos(a), 0, sin(a)) * float(ring) * 1.2)
				p.y = terrain.height(p.x, p.z) + 0.1
			# the capsule starts above the ground so slopes do not count as walls
			query.transform = Transform3D(Basis(), p + Vector3(0, 1.3, 0))
			if space.intersect_shape(query, 1).is_empty():
				return p
	return pos

func _release_controls(v: Node3D) -> void:
	if v.has_method("release_controls"):
		v.call("release_controls")

# Plane/biplane-only mid-mission exit. Alex, live headset: "if I exit from a
# plane I should get a cockpit ejection then a parachute. Biplane I should
# just be falling out and then using parachute." Unlike exit_vehicle() (every
# other vehicle's hatch — instant teleport to standing on the ground),
# this hands the rig off to a PlayerParachute at the plane's own altitude and
# velocity: it free-falls (with a scripted eject pop first if `ejected`),
# then the pilot deploys the chute themselves (trigger or chest-pull — see
# player_parachute.gd), and only reaches on-foot mode once it actually lands
# (see _land_parachute()). The vacated plane/biplane is left flying itself
# on its last input, same "abandon in place" rule as every other hatch exit
# in this game (the tank hatch just leaves the tank sitting there too).
# Dedicated controller binding (hold LEFT trigger ~1s while seated, see
# xr_rig.gd) — works in EVERY vehicle, independent of the hatch levers.
# Planes/biplanes route through the eject/parachute flow; an airborne
# helicopter parachutes too (teleporting from 50m up to the ground reads
# as a bug); everything else uses the normal ground exit.
func request_exit_vehicle() -> void:
	if current_vehicle == null or not is_instance_valid(current_vehicle):
		return
	if Game.player_mode != Game.PlayerMode.SEATED:
		return
	if current_vehicle is PlayerPlane:
		exit_vehicle_airborne(current_vehicle, not current_vehicle.biplane)
	elif current_vehicle is PlayerAlt.Heli \
			and current_vehicle.global_position.y - terrain.height(
				current_vehicle.global_position.x, current_vehicle.global_position.z) > 4.0:
		exit_vehicle_airborne(current_vehicle, false)
	else:
		exit_vehicle()

func exit_vehicle_airborne(v: Node3D, ejected: bool) -> void:
	if not (rig is XRRig) or v == null or not is_instance_valid(v):
		return
	# only the occupied vehicle can be bailed out of: the abandoned aircraft's
	# hatch lever kept firing and spawned a new parachute each time
	if Game.player_mode != Game.PlayerMode.SEATED or v != current_vehicle:
		return
	var chute := PlayerParachute.new(terrain, projectiles, fx)
	world.add_child(chute)
	chute.launch(v.global_transform, v.velocity, ejected)
	current_vehicle = chute
	_release_controls(v)
	rig.call("attach_to_vehicle", chute)  # also wires _rumble_cb, same as every other vehicle
	_retarget_player(world, chute)
	chute.set("_rig", rig)
	Sfx.play_at("switch", v.global_position, -2.0, 0.85)
	if ejected:
		Sfx.play_at("crash", v.global_position, -6.0, 1.3)  # eject-charge pop, pitched up
	rig.hand_l.pulse(0.4, 0.15)
	rig.hand_r.pulse(0.4, 0.15)

# Called by PlayerParachute._land() once it actually touches the ground —
# hands off to the exact same on-foot flow exit_vehicle() uses, just without
# the ground-snap (the parachutist is already standing at terrain height).
func _land_parachute(chute: PlayerParachute) -> void:
	if not (rig is XRRig) or Game.player_mode != Game.PlayerMode.SEATED or current_vehicle != chute:
		return
	var landed := terrain.clamp_to_arena(chute.global_position)
	if landed != chute.global_position:
		landed.y = terrain.height(landed.x, landed.z) + 0.1
	landed = _clear_spot(landed)
	var dismount := Transform3D(chute.global_transform.basis.orthonormalized(), landed)
	if rig.on_foot_body == null or not is_instance_valid(rig.on_foot_body):
		rig.call("set_on_foot_body", OnFootBody.new(terrain, projectiles, fx))
	rig.call("enter_on_foot", world, dismount)
	_retarget_player(world, rig.on_foot_body)
	current_vehicle = null
	chute.queue_free()

func enter_vehicle(v: Node3D) -> void:
	if not (rig is XRRig) or v == null or not is_instance_valid(v):
		return
	if Game.player_mode != Game.PlayerMode.ON_FOOT or not v.visible:
		return   # (invisible = a crashed wreck waiting to respawn)
	var at := v.global_position
	print("[vehicle] entering ", v.name, " at ", at)
	rig.call("attach_to_vehicle", v)
	# whatever was climbed into is now the current vehicle; leaving these on the
	# old one broke exit, bail-out, pause swap and enemy targeting afterwards
	current_vehicle = v
	player = v as PlayerTank
	plane = v as PlayerPlane
	Game.vehicle = _current_vehicle_type()
	_retarget_player(world, v)
	_auto_start_if_third_person(v)
	_apply_ui_visibility(Game.ui_visible)   # fresh cockpit defaults labels visible; respect a prior toggle
	# climbing-in clank + seat click, same haptic language as exit_vehicle()
	Sfx.play_at("switch", at, -2.0, 1.05)
	Sfx.play_at("click", at, -4.0)
	rig.hand_l.pulse(0.3, 0.1)
	rig.hand_r.pulse(0.3, 0.1)

# Alex: "when in third person mode we shouldn't need to do anything to
# 'start' the vehicle unless we're going to properly show the full
# dashboard to a third person player" -- the start ritual (battery switch,
# fuel pump, starter crank) is only discoverable by looking at the physical
# cockpit, which a third-person/chase view never shows. Auto-skip it
# whenever the player's already chosen third person.
func _auto_start_if_third_person(vehicle: Node3D) -> void:
	if Game.third_person and vehicle and vehicle.has_method("quick_start"):
		vehicle.call("quick_start")

func _clear_world() -> void:
	if world:
		world.queue_free()
		world = null
	# on_foot_body lives under the rig (XROrigin3D), not world — see
	# xr_rig.gd's enter_on_foot() — so world.queue_free() never reaches it.
	if rig is XRRig and rig.on_foot_body and is_instance_valid(rig.on_foot_body):
		rig.on_foot_body.queue_free()
		rig.on_foot_body = null
	player = null
	plane = null
	current_vehicle = null

# ---------------------------------------------------------------- autostart (device profiling)
# adb push a config to the app's files dir and the game boots straight into
# a self-playing scene — no one needs to wear the headset:
#   [auto]
#   level="beach"  vehicle="tank"  mutator=""  time=1  demo=true  delay=6.0
const EXT_FILES := "/sdcard/Android/data/com.agilelens.tankcommandervr/files"

func _check_autostart() -> void:
	var cfg := ConfigFile.new()
	# user:// is internal on Android; also check the adb-pushable external dir
	if cfg.load("user://autostart.cfg") != OK and cfg.load(EXT_FILES + "/autostart.cfg") != OK:
		return
	var level: String = cfg.get_value("auto", "level", "beach")
	var delay: float = cfg.get_value("auto", "delay", 6.0)
	print("[auto] autostart: ", level, " in ", delay, "s")
	get_tree().create_timer(delay).timeout.connect(func():
		Game.mode = Game.Mode.SOLO
		Game.level_id = level
		Game.difficulty = int(cfg.get_value("auto", "difficulty", 1))
		Game.mutator = str(cfg.get_value("auto", "mutator", ""))
		Game.vehicle = str(cfg.get_value("auto", "vehicle", "tank"))
		Game.time_of_day = int(cfg.get_value("auto", "time", 0))
		_demo = bool(cfg.get_value("auto", "demo", true))
		start_game())

func _demo_tick(delta: float) -> void:
	if not _demo or Game.state != Game.GState.PLAYING or player == null:
		return
	_demo_t += delta
	if _demo_t < 4.0:
		player.quick_start()
	player.set_stick_drive(Vector2(0.3 * sin(_demo_t * 0.13), 0.85))
	player.set_stick_turret(Vector2(0.5 * sin(_demo_t * 0.3), 0.1 * sin(_demo_t * 0.17)))
	if fmod(_demo_t, 7.0) < delta:
		player.stick_fire()
	if fmod(_demo_t, 19.0) < delta:
		player.stick_rockets()

# ---------------------------------------------------------------- local avatar
# Attaches/drives an AvatarRig for the LOCAL player's own body — SEATED mode
# parents it directly to current_vehicle (net.gd's _crew_avatar precedent,
# same reasoning: tank space never carries the third-person chase offset,
# unlike `rig` itself), ON_FOOT parents it to the on-foot body so it walks
# with the player. Alex, live headset: "what are the blue things following
# me around in the tank?" -- the avatar's hands/arms were visible in FIRST
# PERSON too, floating right next to (not perfectly aligned with) the real
# curl-glove/controller-model hands the player already sees, reading as
# confusing duplicate hands rather than "your own body." Only show the
# local avatar in third person now, where it's unambiguous and is the
# whole reason it exists ("make sure I have a full avatar" was specifically
# about the third-person case) -- first person already has real hand
# visuals doing that job.
func _update_local_avatar(delta: float) -> void:
	# ON_FOOT excluded since v0.6.28: the runner is first-person-only (the
	# on-foot chase cam was removed after scripted QA proved it black-screens
	# in real XR — see xr_rig.gd's history note), and with the camera pinned
	# first-person a `third_person` preference left over from a vehicle would
	# otherwise build the avatar's head right inside the player's own view.
	if Game.state != Game.GState.PLAYING or rig == null or not Game.third_person \
			or Game.player_mode == Game.PlayerMode.ON_FOOT:
		_clear_local_avatar()
		return
	var seated := Game.player_mode == Game.PlayerMode.SEATED
	var parent: Node3D = current_vehicle if seated else (rig.get("on_foot_body") if rig is XRRig else null)
	if parent == null or not is_instance_valid(parent):
		_clear_local_avatar()
		return
	var want_mode := AvatarRig.Mode.SEATED if seated else AvatarRig.Mode.ON_FOOT
	if _local_avatar == null or not is_instance_valid(_local_avatar):
		_local_avatar = AvatarRig.new()
		_local_avatar.configure(want_mode, AvatarCosmetics.tint_for(NetManager.my_id()))
	elif _local_avatar.mode != want_mode:
		_local_avatar.configure(want_mode, _local_avatar.tint)
	if _local_avatar.get_parent() != parent:
		if _local_avatar.get_parent():
			_local_avatar.get_parent().remove_child(_local_avatar)
		parent.add_child(_local_avatar)
	var head_t: Transform3D
	var hand_l_t: Transform3D
	var hand_r_t: Transform3D
	if seated and rig.has_method("local_body_pose"):
		var pose: Dictionary = rig.call("local_body_pose", parent)
		head_t = pose["head"]
		hand_l_t = pose["hand_l"]
		hand_r_t = pose["hand_r"]
	else:
		# on-foot: rig's own position IS the physics-authoritative body
		# location (the addon repositions the origin directly), so no
		# chase-offset correction is needed the way SEATED requires.
		var cam: Node3D = rig.get("camera")
		var hl: Node3D = rig.get("hand_l")
		var hr: Node3D = rig.get("hand_r")
		var inv := parent.global_transform.affine_inverse()
		head_t = inv * cam.global_transform if cam else Transform3D()
		hand_l_t = inv * hl.global_transform if hl else head_t
		hand_r_t = inv * hr.global_transform if hr else head_t
	_local_avatar.set_head_visible(Game.third_person)
	_local_avatar.update_live(delta, head_t, hand_l_t, hand_r_t, {})

func _clear_local_avatar() -> void:
	if _local_avatar and is_instance_valid(_local_avatar):
		_local_avatar.queue_free()
	_local_avatar = null

# Well below anything a level legitimately places you at (rim mountains top
# out around +85, lava_y bottoms out around -3.2) — this only fires if
# something has genuinely fallen through the world (Alex: "if you ever do
# fall too far out of the map, we should have a kill box to refresh you").
# Repositions in place rather than routing through Game.restart(), which
# also zeroes score/wave/hp — a physics glitch shouldn't cost you the run.
const FALL_KILL_Y := -60.0
var _fall_recover_cool := 0.0

func _current_ground_entity() -> Node3D:
	# what the player is in right now: the walking body, not a parked vehicle
	if Game.player_mode == Game.PlayerMode.ON_FOOT and rig is XRRig and is_instance_valid(rig.on_foot_body):
		return rig.on_foot_body
	var veh: Node3D = current_vehicle if is_instance_valid(current_vehicle) else null
	if veh == null:
		for n in get_tree().get_nodes_in_group("player"):
			veh = n
			break
	return veh

func _recover_from_fall(veh: Node3D) -> void:
	if _fall_recover_cool > 0.0 or terrain == null:
		return
	_fall_recover_cool = 1.5
	EventLog.log_event("fall_recover", {"level": Game.level_id, "player_mode": Game.player_mode})
	var spawn_h := terrain.height(terrain.spawn.x, terrain.spawn.y)
	var safe := Vector3(terrain.spawn.x, spawn_h + 1.2, terrain.spawn.y)
	if veh is OnFootBody:
		veh.teleport(Transform3D(Basis(), safe))   # a position write would be undone
	else:
		veh.global_position = safe
	if veh is CharacterBody3D:
		(veh as CharacterBody3D).velocity = Vector3.ZERO
	Sfx.play_at("thud", veh.global_position, 0.0, 0.85)

# ---------------------------------------------------------------- perf + test modes
func _process(delta: float) -> void:
	_demo_tick(delta)
	_update_local_avatar(delta)
	_fall_recover_cool = maxf(0.0, _fall_recover_cool - delta)
	if Game.state == Game.GState.PLAYING:
		var veh := _current_ground_entity()
		if veh and is_instance_valid(veh):
			if veh.global_position.y < FALL_KILL_Y:
				_recover_from_fall(veh)
			# lava is not a swimming pool
			elif Levels.current.has("lava_y") and veh.global_position.y < float(Levels.current["lava_y"]) and Game.alive:
				if veh.has_method("take_damage"):
					veh.take_damage(30.0 * delta, veh.global_position)
				if Game.rng.randf() < delta * 3.0 and fx:
					fx.muzzle_flash(veh.global_position + Vector3(0, 1, 0), 1.2)
	_perf_t += delta
	# every line is flushed to the log file, which can cost several ms: often enough
	# to follow a profiling run (autostart demo), rarely in a real game
	if _perf_t > (2.0 if _demo else 15.0):
		_perf_t = 0.0
		var draws := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
		var prims := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		print("[perf] fps=%d draws=%d prims=%dk proc=%.1fms" % [
			Engine.get_frames_per_second(), draws, prims / 1000,
			Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0])
	if _smoke_frames > 0:
		_smoke_frames -= 1
		if _smoke_frames == 180:
			# drive the menu programmatically
			var m := Game.Mode.PLANE if "--plane" in OS.get_cmdline_user_args() else Game.Mode.SOLO
			if OS.get_environment("SHOT_VEH") != "":
				Game.vehicle = OS.get_environment("SHOT_VEH")
			if menu:
				menu.start_requested.emit(m, OS.get_environment("SHOT_LEVEL") if OS.get_environment("SHOT_LEVEL") != "" else "castle", 1, OS.get_environment("SHOT_MUT"))
		var v: Node3D = player if player else plane
		if _smoke_frames == 120 and v:
			v.call("quick_start")
		if _smoke_frames == 80 and v:
			v.call("set_stick_drive", Vector2(0.2, 1.0))
			v.call("set_stick_turret", Vector2(0.5, 0.2))
		if _smoke_frames == 40 and v:
			v.call("stick_fire")
			v.call("stick_rockets")
			v.call("set_mg", true)
		if _smoke_frames == 30 and v:
			v.call("set_mg", false)
		if _smoke_frames == 25 and Game.endless:
			print("[smoke] endless travel test: ", Game.level_id, " ->")
			endless_travel()
			print("[smoke] arrived: ", Game.level_id, " wave=", Game.wave, " score=", Game.score)
		if _smoke_frames == 0:
			print("[smoke] OK — frames ran clean")
			get_tree().quit(0)

# Automated visual-verification sequence (desktop).
func _run_shot_sequence() -> void:
	var seq := func() -> void:
		await get_tree().create_timer(1.0).timeout
		var cam: Camera3D = rig.get("camera")
		_shot(cam, "00_menu")
		if menu:
			if OS.get_environment("SHOT_TIME") != "":
				Game.time_of_day = int(OS.get_environment("SHOT_TIME"))
			menu.start_requested.emit(Game.Mode.SOLO,
				OS.get_environment("SHOT_LEVEL") if OS.get_environment("SHOT_LEVEL") != "" else "outdoor",
				1, OS.get_environment("SHOT_MUT"))
		await get_tree().create_timer(1.5).timeout
		player.quick_start()
		if OS.get_environment("SHOT_TP") != "":
			Game.third_person = true
			rig.call("_apply_camera_mode")
		await get_tree().create_timer(2.5).timeout
		_shot(cam, "01_cockpit_front")
		cam.rotation = Vector3(-0.05, -1.0, 0)
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "02_cockpit_breech")
		cam.rotation = Vector3(-0.35, 0.9, 0)
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "03_cockpit_console")
		cam.rotation = Vector3(-0.5, 0.0, 0)
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "03b_panel")
		cam.rotation = Vector3.ZERO
		player.set_stick_drive(Vector2(0.15, 1.0))
		await get_tree().create_timer(3.0).timeout
		_shot(cam, "04_driving")
		player.set_stick_turret(Vector2(0.6, 0.1))
		await get_tree().create_timer(2.0).timeout
		player.set_stick_turret(Vector2.ZERO)
		player.stick_fire()
		await get_tree().create_timer(0.35).timeout
		_shot(cam, "05_firing")
		cam.top_level = true
		var p := player.global_position
		print("[shots] tank pos A: ", p)
		cam.global_position = p + Vector3(-7.0, 4.5, -9.0)
		cam.look_at(p + Vector3(0, 1.5, 0))
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "06_exterior")
		cam.global_position = player.global_position + Vector3(10.0, 2.5, 6.0)
		cam.look_at(player.global_position + Vector3(0, 1.8, 0))
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "07_exterior_front")
		await get_tree().create_timer(1.5).timeout
		print("[shots] tank pos B: ", player.global_position)
		player.set_stick_drive(Vector2.ZERO)
		cam.far = 4000.0
		cam.global_position = Vector3(0, 420, 1)
		cam.look_at(Vector3(0, 0, 0))
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "08_map_topdown")
		cam.global_position = Vector3(0, 25, 40)
		cam.look_at(Vector3(0, 45, -240))
		await get_tree().create_timer(0.4).timeout
		_shot(cam, "09_rim_profile")
		print("[shots] done")
		get_tree().quit(0)
	seq.call()

func _shot(_cam: Camera3D, tag: String) -> void:
	var img := get_viewport().get_texture().get_image()
	var dir := "res://out"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var path := ProjectSettings.globalize_path(dir + "/" + tag + ".png")
	img.save_png(path)
	print("[shots] saved ", path)

# Headless CI check for the hangar previews: cycles every vehicle preview,
# several level dioramas and all three TOD states, then quits. Run:
#   godot --headless --path . -- --previewtest
func _run_preview_test() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	for vid in ["tank", "jeep", "plane", "biplane", "heli", "runner", "boat"]:
		_display_vehicle(vid)
		await get_tree().process_frame
		await get_tree().process_frame
		print("[preview-test] vehicle ok: ", vid)
	# every level, not a hand-picked sample — a diorama regression (e.g. the
	# arena_radius-vs-Terrain.HALF pedestal-overflow bug) can easily hide
	# behind a subset that happens to default to the "normal" case
	for lid in Levels.ORDER:
		_display_level(lid)
		await get_tree().process_frame
		var mesh_n := 0
		for c in _diorama_root.get_children():
			if c is Terrain:
				# catch the pedestal-overflow class of bug directly: the
				# scaled terrain half-extent must not exceed the pedestal disc
				var half_extent: float = Terrain.HALF * c.scale.x
				if half_extent > 1.1:
					push_error("[preview-test] diorama %s OVERFLOWS pedestal: half_extent=%.2f" % [lid, half_extent])
				for mi in c.get_children():
					if mi is MeshInstance3D and mi.mesh:
						mesh_n += 1
		print("[preview-test] diorama ok: ", lid, " (meshes=", mesh_n, ")")
	for t in [0, 1, 2]:
		_apply_hangar_tod(t)
		await get_tree().process_frame
	print("[preview-test] ALL OK")
	get_tree().quit(0)
