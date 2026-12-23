# Level definitions. Terrain + WorldDressing read these configs.
class_name Levels
extends Object

static var current: Dictionary = {}

const CONFIGS := {
	"outdoor": {
		"title": "OUTDOOR",
		"rolling": 9.0, "dunes": true, "pond": true,
		"flatten": [],  # village/spawn flatten handled by defaults
		"trees": 230, "rocks": 90,
		"village": {"center": Vector2(120, -120), "count": 12, "spread": 42.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 3,
		"spawn": Vector2(0, 90),
		"mortars": [Vector2(-80, -140), Vector2(170, 40)],
		"tint": Color(1, 1, 1),
		"sun_energy": 1.25,
		"look": {"sun_elev": 26.0, "sun_azim": 40.0, "sun_col": Color(1.0, 0.94, 0.82), "fill_e": 0.26, "fill_col": Color(0.62, 0.70, 0.88), "amb_e": 0.80, "fog_col": Color(0.80, 0.84, 0.86), "fog_begin": 50.0, "fog_end": 340.0, "fog_height": 14.0, "sky_top": Color(0.30, 0.48, 0.72), "sky_horizon": Color(0.78, 0.86, 0.90)},
	},
	"city": {
		"title": "CITY",
		"rolling": 4.0, "dunes": false, "pond": false,
		"flatten": [[Vector2(0, -40), 130.0, 1.0]],
		"trees": 60, "rocks": 30,
		"village": {},
		"city": {"center": Vector2(0, -40), "rows": 5, "cols": 6, "spacing": 26.0,
			"h_min": 7.0, "h_max": 22.0, "street": 9.0},
		"castle": {}, "mud": [],
		"wrecks": 5,
		"spawn": Vector2(0, 140),
		"mortars": [Vector2(-110, -120), Vector2(110, -120), Vector2(0, -170)],
		"tint": Color(0.96, 0.96, 1.0),
		"sun_energy": 1.15,
		"look": {"sun_elev": 21.0, "sun_azim": 118.0, "sun_col": Color(1.0, 0.90, 0.74), "fill_e": 0.28, "fill_col": Color(0.55, 0.64, 0.86), "amb_e": 0.72, "fog_col": Color(0.74, 0.78, 0.84), "fog_begin": 35.0, "fog_end": 280.0, "fog_height": 20.0, "sky_top": Color(0.26, 0.40, 0.66), "sky_horizon": Color(0.72, 0.76, 0.82)},
		"calm_track": "music_city",
	},
	"town": {
		"title": "TOWN",
		"rolling": 7.0, "dunes": false, "pond": true,
		"flatten": [],
		"trees": 300, "rocks": 60,
		"village": {"center": Vector2(40, -60), "count": 26, "spread": 75.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 2,
		"spawn": Vector2(-20, 130),
		"mortars": [Vector2(140, -140)],
		"tint": Color(1.0, 1.0, 0.94),
		"sun_energy": 1.3,
		"look": {"sun_elev": 30.0, "sun_azim": 62.0, "sun_col": Color(1.0, 0.95, 0.84), "fill_e": 0.24, "fill_col": Color(0.60, 0.70, 0.90), "amb_e": 0.85, "fog_col": Color(0.84, 0.86, 0.82), "fog_begin": 60.0, "fog_end": 360.0, "fog_height": 10.0, "sky_top": Color(0.34, 0.52, 0.74), "sky_horizon": Color(0.84, 0.88, 0.84)},
		"calm_track": "music_town",
	},
	"mudpit": {
		"title": "MUDPIT",
		"rolling": 3.5, "dunes": false, "pond": false,
		"flatten": [[Vector2(0, 0), 105.0, -2.5]],
		"trees": 25, "rocks": 45,
		"village": {},
		"city": {}, "castle": {},
		"mud": [Vector2(0, 0), Vector2(45, -35), Vector2(-50, 30), Vector2(20, 55), Vector2(-35, -55)],
		"wrecks": 7,
		"spawn": Vector2(0, 150),
		"mortars": [Vector2(-130, -60), Vector2(130, -60)],
		"tint": Color(0.85, 0.78, 0.7),
		"sun_energy": 1.0,
		"look": {"sun_elev": 48.0, "sun_azim": 200.0, "sun_col": Color(0.86, 0.86, 0.88), "fill_e": 0.34, "fill_col": Color(0.72, 0.72, 0.74), "amb_e": 1.00, "fog_col": Color(0.66, 0.64, 0.60), "fog_begin": 25.0, "fog_end": 200.0, "fog_height": 26.0, "sky_top": Color(0.44, 0.46, 0.50), "sky_horizon": Color(0.62, 0.60, 0.56), "shadow_opacity": 0.35, "cloud": Color(0.55, 0.55, 0.58, 1.0)},
		"calm_track": "music_mudpit",
	},
	"gym": {
		"title": "GYM",
		"rolling": 0.0, "detail": 0.0, "spawn_h": 0.0,
		"dunes": false, "pond": false, "rim": false,
		"flatten": [],
		"trees": 0, "rocks": 0,
		"village": {}, "city": {}, "castle": {}, "mud": [],
		"wrecks": 0,
		"gym": true, "cardboard": true,
		"floor_tex": "court",
		"arena_radius": 105.0,
		"spawn": Vector2(0, 80),
		"spawn_ring": [55.0, 90.0],
		"mortars": [Vector2(-60, -70), Vector2(60, -70)],
		"tint": Color(1, 1, 1),
		"sun_energy": 1.1,
		"look": {"sun_elev": 62.0, "sun_azim": 300.0, "sun_col": Color(0.94, 0.96, 1.0), "fill_e": 0.30, "fill_col": Color(0.86, 0.90, 0.92), "amb_e": 0.95, "fog_col": Color(0.86, 0.90, 0.92), "fog_begin": 20.0, "fog_end": 150.0, "fog_height": 40.0, "sky_top": Color(0.86, 0.90, 0.92), "sky_horizon": Color(0.86, 0.90, 0.92), "interior": true},
		"calm_track": "music_gym",
	},
	"beach": {
		"title": "BEACH",
		"rolling": 3.0, "dunes": true, "pond": false, "coast": true,
		"inland_lift": 1.6, "spawn_h": 1.8,
		"flatten": [],
		"trees": 0, "palms": 70, "rocks": 40,
		"village": {"center": Vector2(60, 60), "count": 8, "spread": 34.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 1,
		"ships": 1,
		"spawn": Vector2(0, 120),
		"mortars": [Vector2(-120, 60)],
		"tint": Color(1.05, 1.0, 0.92),
		"sun_energy": 1.4,
		"look": {"sun_elev": 56.0, "sun_azim": 84.0, "sun_col": Color(1.0, 0.97, 0.88), "fill_e": 0.30, "fill_col": Color(0.55, 0.78, 0.92), "amb_e": 0.95, "fog_col": Color(0.78, 0.90, 0.94), "fog_begin": 70.0, "fog_end": 400.0, "fog_height": 8.0, "sky_top": Color(0.20, 0.52, 0.82), "sky_horizon": Color(0.86, 0.94, 0.94), "cloud": Color(1.0, 1.0, 1.0, 0.38)},
		"calm_track": "music_beach",
		"ambient_loop": "waves_loop",
	},
	"island": {
		"title": "ISLAND",
		"rolling": 6.0, "dunes": false, "pond": false, "island": true,
		"inland_lift": 2.2, "spawn_h": 2.4,
		"flatten": [],
		"trees": 120, "palms": 50, "rocks": 50,
		"village": {"center": Vector2(0, -40), "count": 7, "spread": 30.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 2,
		"ships": 1,
		"arena_radius": 128.0,
		"spawn": Vector2(0, 90),
		"spawn_ring": [50.0, 100.0],
		"mortars": [Vector2(-70, -70)],
		"tint": Color(1.0, 1.02, 0.95),
		"sun_energy": 1.35,
		"look": {"sun_elev": 44.0, "sun_azim": 70.0, "sun_col": Color(1.0, 0.95, 0.84), "fill_e": 0.28, "fill_col": Color(0.52, 0.76, 0.92), "amb_e": 0.90, "fog_col": Color(0.76, 0.88, 0.94), "fog_begin": 65.0, "fog_end": 400.0, "fog_height": 10.0, "sky_top": Color(0.18, 0.50, 0.80), "sky_horizon": Color(0.82, 0.92, 0.94)},
		"calm_track": "music_island",
		"ambient_loop": "waves_loop",
	},
	"archipelago": {
		"title": "ISLES",
		"rolling": 2.5, "dunes": false, "pond": false, "archipelago": true,
		"spawn_h": 4.6, "village_h": 3.4,
		"flatten": [],
		"trees": 50, "palms": 60, "rocks": 40,
		"village": {"center": Vector2(0, 60), "count": 6, "spread": 26.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 1,
		"ships": 2,
		"arena_radius": 190.0,
		"spawn": Vector2(0, 90),
		"spawn_ring": [60.0, 140.0],
		"mortars": [Vector2(-125, -35), Vector2(115, -75)],
		"tint": Color(1.0, 1.0, 0.96),
		"sun_energy": 1.35,
		"look": {"sun_elev": 34.0, "sun_azim": 92.0, "sun_col": Color(1.0, 0.92, 0.78), "fill_e": 0.30, "fill_col": Color(0.50, 0.72, 0.92), "amb_e": 0.85, "fog_col": Color(0.74, 0.86, 0.94), "fog_begin": 80.0, "fog_end": 500.0, "fog_height": 12.0, "sky_top": Color(0.20, 0.48, 0.78), "sky_horizon": Color(0.86, 0.90, 0.92)},
		"calm_track": "music_island",
		"ambient_loop": "waves_loop",
	},
	"volcano": {
		"title": "VOLCANO",
		"rolling": 2.0, "dunes": false, "pond": false, "volcano": true,
		"flatten": [],
		"trees": 0, "rocks": 60,
		"village": {}, "city": {}, "castle": {}, "mud": [],
		"wrecks": 0,
		"arena_radius": 108.0,
		"lava_y": -3.2,
		"spawn": Vector2(0, 55),
		"spawn_ring": [40.0, 62.0],
		"mortars": [],
		"tint": Color(0.52, 0.47, 0.46),
		"sun_energy": 0.85,
		"look": {"sun_elev": 8.0, "sun_azim": 250.0, "sun_col": Color(1.0, 0.52, 0.30), "fill_e": 0.22, "fill_col": Color(0.42, 0.22, 0.24), "amb_e": 0.32, "fog_col": Color(0.42, 0.26, 0.22), "fog_begin": 20.0, "fog_end": 180.0, "fog_height": 34.0, "sky_top": Color(0.07, 0.05, 0.08), "sky_horizon": Color(0.62, 0.24, 0.10), "cloud": Color(0.20, 0.10, 0.08, 0.95)},
		"ambient_loop": "lava_loop",
		"calm_track": "music_volcano",
	},
	"babyroom": {
		"title": "BABY ROOM",
		"rolling": 0.0, "detail": 0.0, "spawn_h": 0.0,
		"dunes": false, "pond": false, "rim": false,
		"flatten": [],
		"trees": 0, "rocks": 0,
		"village": {}, "city": {}, "castle": {}, "mud": [],
		"wrecks": 0,
		"gym": false, "babyroom": true, "baby": true, "army_green": true,
		"floor_tex": "carpet",
		"arena_radius": 112.0,
		"spawn": Vector2(0, 85),
		"spawn_ring": [50.0, 90.0],
		"mortars": [],
		"tint": Color(1, 1, 1),
		"sun_energy": 1.05,
		"look": {"sun_elev": 58.0, "sun_azim": 214.0, "sun_col": Color(1.0, 0.96, 0.90), "fill_e": 0.38, "fill_col": Color(0.98, 0.86, 0.80), "amb_e": 1.05, "fog_col": Color(0.94, 0.90, 0.92), "fog_begin": 25.0, "fog_end": 140.0, "fog_height": 40.0, "sky_top": Color(0.94, 0.90, 0.92), "sky_horizon": Color(0.94, 0.90, 0.92), "interior": true, "shadow_opacity": 0.4},
		"calm_track": "music_toy",
	},
	"debug": {
		"title": "DEBUG: KITCHEN SINK",
		"rolling": 1.5, "dunes": false, "pond": false, "coast": true,
		"flatten": [[Vector2(0, 0), 90.0, 1.0]],
		"trees": 20, "palms": 10, "rocks": 20,
		"village": {"center": Vector2(-90, -90), "count": 4, "spread": 18.0},
		"city": {}, "castle": {}, "mud": [],
		"wrecks": 1,
		"ships": 1,
		"arena_radius": 130.0,
		"spawn": Vector2(0, 40),
		"mortars": [Vector2(40, 20)],
		"tint": Color(1, 1, 1),
		"sun_energy": 1.25,
		"look": {"sun_elev": 26.0, "sun_azim": 40.0, "sun_col": Color(1.0, 0.94, 0.82), "fill_e": 0.26, "fill_col": Color(0.62, 0.70, 0.88), "amb_e": 0.80, "fog_col": Color(0.80, 0.84, 0.86), "fog_begin": 50.0, "fog_end": 340.0, "fog_height": 14.0, "sky_top": Color(0.30, 0.48, 0.72), "sky_horizon": Color(0.78, 0.86, 0.90)},
		"debug_kitchen_sink": true,  # main.gd spawns one-of-everything at close range
	},
	"moon": {
		# Sphere-gravity bonus level (Alex's ask from the godot-xr-tools
		# isolation-test session — the gravity-circle demo mechanic, confirmed
		# working on Quest 3S there). A small planet floats above a dark
		# lunar plain; XR players spawn on-foot ON the planet and walk all
		# the way around it (point-gravity Area3D + XRToolsPlayerBody's
		# native gravity-up handling — see main._build_sphere_world()).
		# No enemy waves: a playground, like the demo it came from.
		"title": "THE MOON (BONUS)",
		"barren": true,
		"rolling": 2.0, "dunes": false, "pond": false,
		"flatten": [[Vector2(0, 0), 70.0, 0.0]],
		"trees": 0, "rocks": 30,
		"village": {}, "city": {}, "castle": {}, "mud": [],
		"wrecks": 2,
		"arena_radius": 110.0,
		"spawn": Vector2(0, 20),
		"mortars": [],
		"tint": Color(0.72, 0.74, 0.85),
		"sun_energy": 0.55,
		"look": {"sun_elev": 40.0, "sun_azim": 20.0, "sun_col": Color(1.0, 1.0, 0.98), "fill_e": 0.10, "fill_col": Color(0.30, 0.45, 0.85), "amb_e": 0.05, "sky_top": Color(0.0, 0.0, 0.01), "sky_horizon": Color(0.02, 0.02, 0.05), "vacuum": true},
		"sphere_world": {"height": 26.0, "radius": 14.0},
		"no_waves": true,
	},
	"castle": {
		"title": "CASTLE",
		"rolling": 6.0, "dunes": false, "pond": false,
		"flatten": [[Vector2(0, -30), 95.0, 2.0]],
		"trees": 140, "rocks": 70,
		"village": {},
		"city": {}, "castle": {"center": Vector2(0, -30)},
		"mud": [],
		"wrecks": 2,
		"spawn": Vector2(0, 150),
		"mortars": [Vector2(-45, -75), Vector2(45, -75)],  # inside the walls
		"tint": Color(1.0, 0.97, 0.9),
		"sun_energy": 1.2,
		"look": {"sun_elev": 15.0, "sun_azim": 108.0, "sun_col": Color(1.0, 0.80, 0.56), "fill_e": 0.30, "fill_col": Color(0.48, 0.52, 0.76), "amb_e": 0.66, "fog_col": Color(0.88, 0.74, 0.58), "fog_begin": 55.0, "fog_end": 320.0, "fog_height": 16.0, "sky_top": Color(0.26, 0.36, 0.62), "sky_horizon": Color(0.94, 0.72, 0.48)},
		"calm_track": "music_castle",
	},
}

const ORDER := ["outdoor", "city", "town", "mudpit", "castle", "gym", "beach", "island", "archipelago", "volcano", "babyroom", "moon", "debug"]
static var cardboard := false   # set at level build; enemies check it
static var army_green := false  # baby room: little green army men

# Battlefields the endless tour may pick: the tour only advances by clearing
# waves, so a level without waves (moon) ends it, and debug is a test map.
static func tour_levels() -> Array:
	return ORDER.filter(func(id: String) -> bool:
		var c: Dictionary = CONFIGS[id]
		return not c.get("no_waves", false) and not c.get("debug_kitchen_sink", false))

static func get_config(id: String) -> Dictionary:
	return CONFIGS.get(id, CONFIGS["outdoor"])

# mud slow-zone query (set by WorldDressing at build)
static var mud_pools: Array = []
static var mud_radius := 26.0

static func mud_factor(pos: Vector3) -> float:
	for p in mud_pools:
		if Vector2(pos.x, pos.z).distance_to(p) < mud_radius:
			return 0.5
	return 1.0
