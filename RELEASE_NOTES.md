# Tank Commander VR v0.8.3

- Game logs are now tagged with a random number made up by your install, no longer with the headset's
  hardware id. Reinstalling the game changes it.

# Tank Commander VR v0.8.2

## The baby is the bad guy
- **A real villain:** the Baby Room's giant baby now has horns, glowing red eyes and a fanged grin, and it
  comes after you. It turns slowly and stops to laugh after landing a stomp, so you can dodge it and get away.
  It has new lines, and it takes losing badly.
- **One boss in co-op:** both players now see the same baby hunt, fall and come back. Before, the friend who
  joined had a separate one that never fell.
- **New critter:** the green hissing one is now a spiky puffball that swells before it pops.
- **Logs:** an AUTO-SEND LOGS switch on the main menu stops the last session's game log being sent by itself.
  UPLOAD LOG still sends the current one when you press it.

# Tank Commander VR v0.8.1

## Fights with a plan, and enemies that face you
- **Waves have themes:** armour column, jeep rush, air raid, infantry attack. Each is announced, and every
  fifth is led by a red commander tank that always leaves a repair crate.
- **Rewards:** clearing a wave pays at once, with a bonus for not taking a scratch.
- **Aim markers** in the jeep, boat, helicopter and planes, with a second marker for bombs. Hits that do not
  kill are confirmed, and the last enemies of a long wave are pointed out.
- **Readable hints:** every vehicle has a proper hint card that leaves once you know the controls, and the
  tank's score and hints are no longer hidden inside its armour.
- **Helicopter cockpit:** the instruments were behind the pilot. They now sit in the nose, with a clear view down.
- **Enemies:** planes flew tail first and soldiers walked at you backwards. Fixed, and soldiers have legs.
- **Fair hits:** bullets passed straight through every vehicle but the tank, and through you on foot.
- **Driving:** the jeep no longer drives through buildings or along the sea bed, the boat can reverse, and a
  plane you are not steering climbs over mountains. Holding the exit trigger a little long no longer puts
  you straight back in the seat.
- **Smoother:** far less processor work per frame in a full fight.
- `tuning.cfg`: 21 settings that did nothing now work.

# Tank Commander VR v0.8.0

## Sturdier, clearer, more rewarding
- **The washed-out look is gone.** A fog setting was veiling everything, cockpit and hands included.
- **Fight feedback:** kill popups and streak bonuses, a marker pointing at incoming fire, repair and
  ammo crates from wrecks, and your best score kept for every battlefield.
- **Menus:** bigger readable text (headings were being painted over), a pause board that fits inside
  the cockpit with Quit to hangar, and the hangar remembers your last mission.
- **Multiplayer:** an online guest now joins the host's mission instead of starting solo, a guest is
  no longer stranded when the host leaves, vehicle fire is visible to your opponent, and Versus is
  first to 5 with a result board and an automatic rematch.
- **Solo fixes:** Volcano no longer destroys your tank at spawn; Endless no longer hops maps forever;
  swapping vehicles no longer freezes the enemy; getting out, falling, lava and arena edges behave
  on foot; the jeep's steering wheel is a wheel again.

# Tank Commander VR v0.7.0

## A new app, a new key — and everything since v0.6.29
- **This is a brand-new App Lab app** ("Tank Commander VR (Alpha)"). The signing key behind the original alpha was lost, and Meta
  can never update an app signed by a different key, so the old alpha is frozen at v0.6.29. New invite link:
  https://www.meta.com/s/53lmhEPTk. The package name changed to `com.agilelens.tankcommandervr`, so the new build installs alongside
  the old one — uninstall the old one if you don't want both. The release key is now purpose-made, backed up in three places, and
  every build is checked against its recorded fingerprint before upload.
- **Cockpit controls you can actually reach and trust** (the v0.6.30 audit): switches fire once per touch instead of repeating,
  buttons release when your hand leaves, grips have proper hold/release thresholds and one hand can't steal the other's control,
  firing the turret stick no longer also applies throttle, and grabbing a control now beats the empty-hand fire fallback.
- **Closer controls:** tillers moved from ~75cm to ~43cm from your shoulder, the rocket cover, IR switch and horn pulled in by
  10-50cm, and the reload lever now stays in reach through a full turret traverse.
- **Radio knobs turn with a wrist twist**, with arc-dragging kept as a fallback.
- **Clearer guidance:** shorter two-line prompts, bigger outlined labels, blue coaching for the next control, amber proximity feedback.
- **Quest Touch Plus controllers** now have an explicit input profile (previously the game's actions could sit inactive under
  Meta XR Simulator), and hand tracking no longer overrides live controllers.
- **Lighter rendering:** the thermal sight renders at 30Hz, and hidden debug text and an unsupported scaling option are gone.
- Includes the **v0.6.29 visual identity pass**: per-level lighting, real shadows, atmospheric haze, procedural clouds, juicier
  explosions, and the foveation fix.

# Tank Commander VR v0.6.29

## The visual identity pass — real shadows, atmosphere, per-level lighting
- **Real-time shadows.** Every light in the game ran shadowless in the
  shipped build even though the store screenshots were always captured
  with shadows on — the store art looked better than the actual game.
  Tanks, buildings, and props now cast proper contact shadows.
- **The mountains aren't a brown wall anymore.** Distant terrain used to
  darken toward black with range; it now fades toward the sky's horizon
  color instead, like real atmospheric haze — the biggest single change to
  how the world reads at a glance.
- **Every level has its own lighting personality now** instead of one
  global noon: castle glows at a raking golden-hour angle, volcano is an
  ash-choked near-monochrome, moon is a true black-sky vacuum with
  jet-black shadows, mudpit is a flat grey overcast, and so on across all
  13 battlefields. Time of day (day/golden hour/night) now modifies each
  level's look instead of overriding it, so golden hour on the beach and
  golden hour at the castle read as different places.
- **Fog you can actually see**, with a warm glow toward the sun, plus
  procedural cloud cover in the sky (no imported textures, generated at
  boot).
- **Juicier explosions:** more, smaller fireballs with a real scale-pop
  instead of drifting-balloon particles, a two-stage detonation flash, and
  an XR-safe "screen punch" on big hits (a brief exposure bump — never
  camera shake, which is a comfort hazard in VR).
- **Foveated rendering was probably never actually engaging** — the
  setting was there, but the required `vrs_mode` flag on the XR viewport
  wasn't, which the Vulkan Mobile renderer needs to use it. Fixed; should
  free up real GPU headroom on-device.

# Tank Commander VR v0.6.28

## On-foot camera fix — a real XR bug caught by live scripted QA
- **Third-person camera cycling on foot could black-screen the game.** The
  detached chase-camera added for on-foot third/far-person view worked on
  desktop but was fundamentally incompatible with real XR headsets (an XR
  camera's transform gets rewritten from the real headset pose every
  frame, which a "detached" camera fights). Found and confirmed by an
  automated headset-streaming test, not manual play. Fixed by removing the
  on-foot detached camera entirely rather than patching it further —
  camera cycling on foot is now a no-op; seated vehicles still get the
  full 1st/3rd/far-3rd cycle.

# Tank Commander VR v0.6.27

## The release-prep blitz — controls deconflicted, multiplayer hardened, radio expanded
- **Button fixes (big one):** Y, B, and A each secretly did TWO things per
  press — recalibrating your seat also RESET YOUR WHOLE RUN, firing rockets
  also toggled the HUD, and firing the MG also changed the radio station.
  Now: tap = the common action (recalibrate / rockets / radio), hold = the
  rare one (respawn / HUD toggle), MG unchanged on A-hold. Two-hand chords
  (seat swap, host tools) no longer leak into any of them.
- **Thermal sight actually works now** (the v0.6.25 fix accidentally
  re-broke it a different way), and the display moved off the side window.
- **Multiplayer over the internet (relay) fixed for real:** seat swap, host
  map/difficulty/team changes, and driving after a seat swap were all
  silently dead over the relay — every one now works. Room capped at 2
  players (no more strangers colliding in the shared room), and a host
  disconnect now ends the session cleanly instead of freezing it.
- **Radio: two new stations.** SAIGON FM — a wartime morning-DJ station
  with 16 all-new lines ("GOOOOD MORNING, TANK COMMANDERS!") — and TOUR FM,
  which shuffles every level's music. Radio knob + A-tap both cycle all 7.
- **Other vehicles caught up:** jeep + boat gun elevation had the same
  inversion the tank had; heli's physical yaw pedals were dead (stick was
  overwriting them); parachute drift now agrees between both sticks.
- **Boot is faster** (~1s less startup hitch — voice lines now load in the
  background) and the APK is ~40MB smaller (store art was shipping inside it).
- **5 new easter eggs.** Honk responsibly. Flip switches irresponsibly.
  Basketball counts. Cabbage has consequences. Listen closely on the moon.

# Tank Commander VR v0.6.25

## Live playtest fix batch — controls, camera modes, gunner seat, thermal sight
- **Gunner seat**: swap between a hull-fixed driver view and a turret-fixed
  gunner view (grips+Y in solo, or the existing co-op seat-swap). Solo holds
  the last drive command while you're in the gunner seat.
- **Three camera modes**: first-person, third-person, and a new far
  third-person (another 20' back). Works seated and on foot — on-foot third
  person is now a real chase cam (it never actually pulled back before).
- **Live thermal sight**: the tank's thermal display is a real camera feed
  that tracks the gun's aim now, with a false-color heat-cam look — was a
  static decorative texture before.
- **Fixed**: plane thumbstick steering (was locking up after the first
  input), tank gun elevation was backwards front-to-back, radio knobs
  couldn't actually be turned, controller-model/lever visuals reading
  backwards on the Y axis, on-foot pickup reach (was floor-only), a
  round-timer sync bug over the Cloudflare relay fallback.
- **New**: right-A cycles the radio station in any vehicle; crash logs now
  auto-upload on next boot as a safety net alongside the manual button.

## Known issues going into this build
- Radio silence and "plane roll doesn't respond to the right stick" were
  reported live but did not reproduce in testing (music/talk/roll all
  verified working in a real session) — flag again if still present.
- On-foot third-person black screen: root cause unconfirmed, hardened the
  likely code path (camera transform on mode switch) but couldn't reproduce
  directly.

# Tank Commander VR v0.6.19

## Multiplayer vehicle support + security fix
- **VERSUS mode now supports tank, jeep, boat, and plane** (was silently
  forced to tank regardless of your pick). Co-op stays tank-only for now —
  it needs real driver/gunner seat infrastructure the other vehicles don't
  have yet. Jeep/boat opponents replicate position correctly but their gun
  doesn't visibly track aim yet (their meshes are one fused piece, unlike
  the tank's separate turret — a follow-up item).
- Fixed a real, separate co-op bug found along the way: the coax machine gun
  never actually fired for whoever was in the gunner seat as the client.
- Rotated a Cloudflare relay token that had been committed in plaintext.

# Tank Commander VR v0.6.18

## The big overnight batch
- **MP join crash fixed** — joining a host no longer crashes the host.
- **Spider-Man powers are earned, not free** — grapple and climb only work
  after you find the pickups; climbing now works on terrain, buildings,
  rocks, trees, and castle walls, not just a narrow allowlist.
- **Coffee** is a real pickup now (reflex/reload boost); energy drink got a
  proper drink animation (fizz, gulp, crushed can).
- **Weather**: fog joins rain/storm. **Volcano** is a real level with
  flowing lava and lethal eruptions (no more grass on the volcano — basalt/
  ash/steam only). The baby-room boss can finally be killed.
- **Multiplayer**: round timer + live score + end-of-round tally, host
  god-mode (change map/mode/difficulty, spawn bots — two-hand-grip
  gestures), co-op seat-swap hotkey, player names, team colors.
- **"Four arms" avatar bug fixed** — the controller model and the hand
  glove were both rendering at once.
- **Vehicles**: right trigger drives every vehicle forward now; the jeep
  got a real steering wheel; the plane spawns facing into the map instead
  of away from it; runner mode got snap/smooth turning and a stick-sprint
  option.
- **Persistent-host fallback**: if no one's on your Wi-Fi, the game now
  falls back to an online relay room automatically, with reconnect. New
  "Upload Log" button in the menu ships your session log for support
  without ever plugging the headset in.
- 3 new weapons (burst SMG, mini-howitzer, close-range spread gun); fixed
  the store page's 360° preview image (4 of 6 faces were mirrored wrong).

# Tank Commander VR v0.6.9 – v0.6.17

## Vehicles, avatars, and lobby polish
- New **JEEP** vehicle (open-top 4x4, rear-mounted tank gun).
- Real Rec Room-style procedural avatars — helmet, vest, backpack, belt,
  shoulder pads — with a proper arm-IK fix (arms used to solve toward the
  map origin instead of your actual hand position).
- Grapple/climb-the-world added (later gated behind pickups in v0.6.18).
- Controller aim pose now always wins the menu ray over hand-tracking, so
  the menu doesn't get hijacked when both are active at once.
- Lobby: live vehicle turntable, level diorama preview, framerate fix
  (previews no longer build full mission-grade collision).
- THE MOON — a sphere-gravity bonus level.
- Fixed the periscope glass rendering as solid white (a recurring Mobile-
  renderer alpha-blend bug — the glass pane was removed rather than
  re-tuned a third time), left-stick Y-axis settled, enemy spawn rings
  brought closer in.

# Tank Commander VR v0.6.5 – v0.6.8

## On-foot mode, real hands, and the pause menu
- **On-foot locomotion** (dismount your vehicle, walk/sprint/grapple/climb)
  built on `godot-xr-tools`, with full procedural avatars for seated and
  on-foot crew alike.
- **The controller pose bug, finally found**: `XRController3D` pose names
  were the action-map names instead of the engine's own names, so
  controller poses never resolved at all — this silently broke the glove
  visual, hatch levers, and on-foot movement together, and turned out to be
  the root cause behind several rounds of earlier "hands are broken"
  investigation.
- Pause menu now freezes the level in place instead of tearing it down;
  quitting to the hangar is a deliberate choice from that menu.
- AI tanks bias their patrol toward the player instead of wandering fully
  at random — first contact used to sometimes take a very long time.
- Every generated mesh (boxes, cylinders) had been rendering inside-out
  since v0.1 — Godot's front-face winding is clockwise, not the convention
  everything was originally built against. Fixed globally.

# Tank Commander VR v0.6.4

## Hand position fix (round 4)
- Real lead from v0.6.3's debug numbers: pinch/grip values were changing
  correctly, but hands still couldn't hover/grab anything — meaning the
  game didn't know WHERE your hand actually was. Found it: the OpenXR
  extension that makes bare-hand pinch/grasp map to trigger/grip also
  synthesizes a controller-style position that isn't your real tracked
  hand position, and the game was preferring that stale synthesized
  position over the real one. Now prefers the real hand-tracking position
  whenever it's available.

# Tank Commander VR v0.6.3

## More VR hands fixes (round 3)
- **Reverted the "every material two-sided" fix from v0.6.2** — it made the
  cockpit interior worse (the tank's outer hull, previously correctly hidden
  from inside, started showing through as a big flat panel). The actual
  flipped-normal bugs still need individual fixes, not a blanket change.
- **Controller model relit** — it was on the same dim lighting group as the
  cockpit walls, which likely made it read as nearly invisible even when
  correctly positioned. Now lit normally.
- **Hands now show a small colored dot at the fingertip**: white/neutral by
  default, yellow when near something grabbable, green while holding it —
  so you can see whether the game even detects your hand near something.
- Added an on-device debug readout (small text, always in view) showing
  live tracking/grip/trigger numbers per hand — temporary, to figure out
  exactly what's still not working with hand-tracking interaction.

# Tank Commander VR v0.6.2

## VR hands fixes
- **Controller model now actually renders on Quest 3S** — v0.6.1's controller
  model used a Meta OpenXR extension that turns out unsupported on this
  specific headset (worked on paper, invisible in practice). Swapped to a
  bundled model that's animated by hand instead.
- **Bare hands can now grab and interact**: pinch (thumb+index) fires the
  trigger, squeeze the other three fingers to grip — matches the "hands
  work too" hint that's been on the main menu all along.
- **Fixed a pile of inside-out-looking geometry** (flipped normals) —
  every material renders both sides for now.
- **Version + build time on the main menu** (bottom-left corner) — so you
  can always tell which build you're actually running.

# Tank Commander VR v0.6.1

## VR hands update
- **Real Touch controller model**: both hands now show the actual runtime
  controller geometry (fetched live from the OS, animated by real button/
  trigger/thumbstick input) instead of a placeholder box.
- **Real hand-tracking mesh**: set the controllers down and your actual
  hand shape appears, posed live from Quest hand tracking.
- Fixed VR controllers/hands not being tracked at all on some sessions
  (an OpenXR extension flag gap that could silently break every controller
  binding, not just hand tracking).

# Tank Commander VR v0.6.0

## The "solid ground" update
- **Fixed the floating trees / incomplete geometry** from v0.5.0: every prop
  now grounds to the lowest terrain point under its footprint (trees, rocks,
  palms, buildings, castle walls, wrecks, berms, umbrellas, toys), verified
  by an automated per-instance gap checker across all 10 levels.
- **Fixed the flooded-world renderer bug**: water and lava planes fought the
  terrain for depth on Quest's renderer, drowning beaches and islands.
  Water/lava are now painted into the terrain itself — coasts, the island,
  and the volcano caldera (now glowing!) read correctly everywhere.
- Gym court and baby-room floors are perfectly flat; no more wall-base gaps.

## New
- **ENDLESS TOUR mode**: every 3 cleared waves the battle moves to a random
  new battlefield at a random time of day. Score and wave escalation carry;
  your engine arrives already running.
- **HELP ON/OFF** in the menu (remembered between sessions): turns coaching
  voice lines and cockpit hint text off for veterans. New rocket + radio
  tutorial hints for first-timers. The game-over rescue hint always shows.
- New Dad-voice lines for travel, endless mode, and help toggling.
- Cockpit interior dressing: shell ready-rack, stowage, first-aid box,
  pipes, extinguisher, roof ribs (same single draw call).
- Ground macro-color variation — terrain reads varied at any distance.
- Volcano is basalt-dark with emissive lava; tanks refuse to drive into it.

## Perf
- 72/72 FPS locked on Quest 3S, App GPU 9.2 ms avg of 13.8 budget
  (golden-hour beach, full combat demo, glow on).
- Foveation default now 2 (sharper periphery) — A/B measured free.
