"""Two real game processes, one local relay stub, assertions from both sides.

    python tools/net_check.py --godot <godot_console.exe> --out <data-volume dir>
    python tools/net_check.py ... --only lan_coop,relay_coop

Each scenario starts fresh processes running tools/net_harness.tscn (the real
main.tscn), presses the same menu buttons a player does, and reads both sides'
state back. Any script or engine error in either process fails the scenario.

Nothing leaves the machine: LAN beacons go to 127.0.0.1 on per-run ports, the
relay is the stub below (a port of multiplayer/worker.js) and log uploads point
at a dead endpoint. Needs the `websockets` package.
"""
import argparse
import asyncio
import json
import os
from pathlib import Path
import re
import shutil
import socket
import sys
import time
import uuid

from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

PROJECT = Path(__file__).resolve().parent.parent
BAD = re.compile(r"SCRIPT ERROR|Parse Error|^\s*ERROR:|USER ERROR|previously freed")
# Engine noise at shutdown that is not game code (same list as run_checks.py).
NOISE = re.compile(r"ObjectDB instances|resources still in use|RID.*leaked|"
                   r"Pages in use exist at exit|orphan StringName|were leaked")

SOLO, COOP, VERSUS = 0, 1, 2
ENET, RELAY = 1, 2
VEHICLE_INDEX = {"tank": 0, "jeep": 1, "plane": 2, "biplane": 3, "heli": 4, "runner": 5, "boat": 6}
REMOTE_TYPE = {"tank": 0, "jeep": 1, "boat": 2, "plane": 3}


class Fail(Exception):
    pass


# ------------------------------------------------------------------ relay stub
class Relay:
    """Mirrors multiplayer/worker.js: 2-socket rooms, first socket is host."""

    def __init__(self):
        self.rooms = {}       # path -> {ws: {"id", "host"}}
        self.log = []         # (sender_is_host, message dict)
        self.refuse = False   # outage: close new sockets immediately

    async def start(self):
        self.server = await serve(self.handle, "127.0.0.1", 0)
        self.port = self.server.sockets[0].getsockname()[1]
        return "ws://127.0.0.1:%d/ws" % self.port

    async def stop(self):
        self.server.close(close_connections=True)
        await self.server.wait_closed()

    def members(self, path="/ws/main"):
        return list(self.rooms.get(path, {}).values())

    async def send(self, ws, obj):
        try:
            await ws.send(json.dumps(obj))
        except ConnectionClosed:
            pass

    async def broadcast(self, room, obj, exclude=None):
        for other in list(room):
            if other is not exclude:
                await self.send(other, obj)

    async def handle(self, ws):
        if self.refuse:
            ws.transport.abort()
            return
        room = self.rooms.setdefault(ws.request.path, {})
        # a room without its host is over: clear out whoever is still in it
        if not any(m["host"] for m in room.values()):
            for old in list(room):
                room.pop(old)
                await self.send(old, {"type": "host_left"})
                await old.close(4002, "host gone")
        if len(room) >= 2:
            await self.send(ws, {"type": "full"})
            await ws.close(4001, "room full")
            return
        me = {"id": str(uuid.uuid4()), "host": len(room) == 0, "color": len(room), "ws": ws}
        # (the eviction above keeps "empty" and "has no host" the same thing)
        roster = [{"id": m["id"], "color": m["color"]} for m in room.values()]
        room[ws] = me
        await self.send(ws, {"type": "welcome", "id": me["id"], "color": me["color"],
                             "host": me["host"], "roster": roster})
        await self.broadcast(room, {"type": "join", "id": me["id"], "color": me["color"]}, ws)
        try:
            async for raw in ws:
                msg = json.loads(raw)
                self.log.append((me["host"], msg))
                if msg.get("type") == "state":
                    await self.broadcast(room, {"type": "state", "id": me["id"], "color": me["color"],
                                                "s": msg.get("s")}, ws)
                elif msg.get("type") != "analytics":
                    out = dict(msg, byId=me["id"], byColor=me["color"], byHost=me["host"])
                    await self.broadcast(room, out, ws if msg.get("echo") is False else None)
        except ConnectionClosed:
            pass
        finally:
            room.pop(ws, None)
            await self.broadcast(room, {"type": "leave", "id": me["id"]})
            if me["host"]:
                await self.broadcast(room, {"type": "host_left"})

    def drop(self, host):
        """Cut one side's socket without a close handshake (Wi-Fi blip)."""
        for m in self.members():
            if m["host"] == host:
                m["ws"].transport.abort()
                return
        raise Fail("relay has no %s socket to drop" % ("host" if host else "guest"))


# ------------------------------------------------------------------ game process
class Game:
    def __init__(self, ctx, label, env):
        self.ctx, self.label, self.env = ctx, label, env
        self.seq = 0
        self.proc = self.reader = self.writer = None

    async def start(self):
        connected = asyncio.get_running_loop().create_future()

        def on_conn(r, w):
            if not connected.done():
                connected.set_result((r, w))

        self.ctrl = await asyncio.start_server(on_conn, "127.0.0.1", 0, limit=1 << 22)
        profile = self.ctx.out / "profile" / self.label
        shutil.rmtree(profile, ignore_errors=True)
        profile.mkdir(parents=True)
        self.log = self.ctx.out / (self.label + ".log")
        env = dict(os.environ, **self.env, APPDATA=str(profile), XDG_DATA_HOME=str(profile),
                   TCVR_NET_CTRL=str(self.ctrl.sockets[0].getsockname()[1]))
        self.fh = self.log.open("wb")
        self.proc = await asyncio.create_subprocess_exec(
            self.ctx.godot, "--headless", "--xr-mode", "off", "--path", str(PROJECT),
            "tools/net_harness.tscn", stdout=self.fh, stderr=self.fh, env=env)
        try:
            self.reader, self.writer = await asyncio.wait_for(connected, 60)
        except asyncio.TimeoutError:
            raise Fail("%s never connected to the orchestrator (%s)" % (self.label, self.log))
        await self.wait(lambda s: s["has_menu"] and s["state"] == "menu", 30, "hangar menu up")

    async def stop(self):
        if self.proc is None:
            return
        if self.proc.returncode is None:
            try:
                self.writer.write(b'{"cmd":"quit"}\n')
                await self.writer.drain()
                await asyncio.wait_for(self.proc.wait(), 15)
            except Exception:
                self.proc.kill()     # only ever the child this object started
                await self.proc.wait()
        self.writer and self.writer.close()
        self.ctrl.close()
        self.fh.close()

    def errors(self):
        text = self.log.read_text(encoding="utf-8", errors="replace")
        return [l.strip() for l in text.splitlines() if BAD.search(l) and not NOISE.search(l)]

    async def _rpc(self, msg):
        self.seq += 1
        msg["id"] = self.seq
        try:
            self.writer.write((json.dumps(msg) + "\n").encode())
            await self.writer.drain()
            line = await asyncio.wait_for(self.reader.readline(), 30)
        except (asyncio.TimeoutError, ConnectionError):
            raise Fail("%s stopped answering (%s)" % (self.label, self.log))
        if not line:
            raise Fail("%s exited (%s)" % (self.label, self.log))
        return json.loads(line)

    async def state(self):
        return (await self._rpc({"cmd": "state"}))["value"]

    async def ev(self, expr):
        out = await self._rpc({"cmd": "eval", "expr": expr})
        if "error" in out:
            raise Fail("%s: eval %r: %s" % (self.label, expr, out["error"]))
        return out.get("value")

    async def wait(self, pred, timeout, what):
        end = time.monotonic() + timeout
        while True:
            s = await self.state()
            if pred(s):
                return s
            if time.monotonic() > end:
                raise Fail("%s: timed out after %ss waiting for %s\n        state=%s"
                           % (self.label, timeout, what, json.dumps(s)))
            await asyncio.sleep(0.15)

    # ---- the player's actions
    async def press(self, *ids):
        for i in ids:
            await self.ev('menu._press("%s")' % i)

    async def set_vehicle(self, vid):
        await self.ev('menu.set("sel_vehicle", %d)' % VEHICLE_INDEX[vid])

    async def host(self, mode="coop", level=None, diff=None, mut=None, vehicle=None):
        await self.press("mode:" + mode)
        if level:
            await self.press("level:" + level)
        if diff is not None:
            await self.press("diff:%d" % diff)
        if mut is not None:
            await self.press("mut:" + mut)
        if vehicle:
            await self.set_vehicle(vehicle)
        await self.press("start")
        return await self.wait(lambda s: s["state"] == "playing", 15, "level start")

    async def solo(self):
        return await self.host("solo")

    async def join(self, vehicle=None):
        if vehicle:
            await self.set_vehicle(vehicle)
        await self.press("mode:join")

    async def quit_to_menu(self):
        await self.ev("main.to_menu()")
        await self.wait(lambda s: s["state"] == "menu" and s["has_menu"], 10, "back in the hangar")

    async def pause(self):
        await self.ev("Game.toggle_pause()")
        await self.wait(lambda s: s["paused"] and s["boards"] >= 1, 5, "pause board")

    async def calm(self):
        """Stop new waves so damage and counts stay deterministic."""
        await self.ev('main.get_tree().get_first_node_in_group("enemy_manager").set("_running", false)')


# ------------------------------------------------------------------ scenarios
class Ctx:
    def __init__(self, godot, out, name):
        self.godot, self.name = godot, name
        self.out = out / name
        shutil.rmtree(self.out, ignore_errors=True)
        self.out.mkdir(parents=True)
        self.games, self.failures = [], []
        self.relay = Relay()
        self.ports = [free_port() for _ in range(4)]

    async def game(self, label, relay_url=None, lan=True):
        """lan=False puts this process on another beacon port: a different network."""
        env = {
            "TCVR_LAN_ADDR": "127.0.0.1",
            # (two processes on one machine cannot share a listen port)
            "TCVR_PORT": str(self.ports[0] if lan else self.ports[3]),
            "TCVR_BCAST_PORT": str(self.ports[1] if lan else self.ports[2]),
            "TCVR_RELAY_URL": relay_url or self.relay_url,
            "TCVR_LOG_URL": "http://127.0.0.1:9/logs",
        }
        g = Game(self, label, env)
        self.games.append(g)
        await g.start()
        return g

    def expect(self, ok, what):
        if not ok:
            self.failures.append(what)


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def dist(a, b):
    return sum((x - y) ** 2 for x, y in zip(a, b)) ** 0.5


def joined(mode):
    return lambda s: s["state"] == "playing" and s["client"] and s["mode"] == mode


async def pair(ctx, mode="coop", guest_lan=True, host_vehicle=None, guest_vehicle=None, **kw):
    """Host starts a level, guest presses JOIN GAME; returns both once linked."""
    h = await ctx.game("host")
    g = await ctx.game("guest", lan=guest_lan)
    await h.host(mode, vehicle=host_vehicle, **kw)
    await h.calm()
    if not guest_lan:
        await h.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 12, "host registered on the relay")
    await g.join(vehicle=guest_vehicle)
    want = COOP if mode == "coop" else VERSUS
    await g.wait(joined(want), 20, "guest joined the host's %s game" % mode)
    await g.calm() if mode == "versus" else None
    await h.wait(lambda s: s["has_player"], 10, "host sees the guest")
    return h, g


async def coop_play(ctx, h, g):
    """The shared co-op checks, identical on both transports."""
    hs, gs = await h.state(), await g.state()
    for key in ("mode", "level", "diff", "mutator"):
        ctx.expect(hs[key] == gs[key], "coop %s differs: host=%s guest=%s" % (key, hs[key], gs[key]))
    ctx.expect(gs["puppet"], "guest tank is not a puppet")
    ctx.expect(hs["driver_is_host"] and gs["driver_is_host"], "host should start as driver")
    await g.wait(lambda s: s["round_active"] and s["round_left"] > 0, 8, "round clock reaches guest")
    await h.wait(lambda s: s["peer_name"] == gs["name"], 8, "host knows guest name")
    await g.wait(lambda s: s["peer_name"] == hs["name"], 8, "guest knows host name")
    await h.wait(lambda s: s["crew_avatar"], 8, "host shows the guest's crew avatar")
    await g.wait(lambda s: s["crew_avatar"], 8, "guest shows the host's crew avatar")
    # ...but not while its head is where the player's own eyes are
    await g.wait(lambda s: not s["crew_shown"], 4, "host's head is out of the guest's eyes")
    await h.wait(lambda s: not s["crew_shown"], 4, "guest's head is out of the host's eyes")
    await g.ev('main.rig.camera.set("position", Vector3(0, 0, 3))')
    await g.wait(lambda s: s["crew_shown"], 4, "crew mate is visible from a step away")
    await g.ev('main.rig.camera.set("position", Vector3(0, 0, 0))')

    # the driver powers the tank (the turret is dead without the battery)
    await g.wait(lambda s: "BATTERY" in s["hint"], 5, "gunner is told to ask for power")
    ctx.expect((await h.state())["hint"] == "", "the driver got the gunner's power hint")
    await h.ev("tank.quick_start()")
    await h.wait(lambda s: s["engine"], 8, "engine start")
    await g.wait(lambda s: s["engine"], 5, "guest mirrors engine")
    await g.wait(lambda s: s["battery"] and s["hint"] == "", 5, "hint clears once there is power")

    # gunner aim, client -> host, mirrored back
    start = (await h.state())["turret"]
    await g.ev("tank.set_stick_turret(Vector2(1, 0))")
    await h.wait(lambda s: abs(s["turret"] - start) > 0.3, 8, "gunner aim turns the host turret")
    await g.ev("tank.set_stick_turret(Vector2(0, 0))")
    await asyncio.sleep(1.5)
    hs, gs = await h.state(), await g.state()
    ctx.expect(abs(hs["turret"] - gs["turret"]) < 0.2, "turret out of sync: %.2f vs %.2f" % (hs["turret"], gs["turret"]))

    # coax MG: host fires it, guest must see tracers
    await g.ev("tank.set_mg(true)")
    await h.wait(lambda s: s["gunner_mg"] and s["shots"] > 0, 8, "guest MG fires on the host")
    await g.wait(lambda s: s["shots"] > 0, 5, "guest sees its own MG tracers")
    await g.ev("tank.set_mg(false)")
    await h.wait(lambda s: not s["gunner_mg"] and s["shots"] == 0, 8, "MG stops")

    # cannon from the stick: host fires, auto-reloads, both show the same count
    ammo = (await h.state())["ammo"]
    await g.ev("tank.stick_fire()")
    await h.wait(lambda s: not s["loaded"], 5, "guest fire reaches the host cannon")
    await h.wait(lambda s: s["loaded"] and s["ammo"] == ammo - 1, 8, "stick fire auto-reloads")
    await g.wait(lambda s: s["loaded"] and s["ammo"] == ammo - 1, 5, "guest mirrors ammo")
    rockets = (await h.state())["rockets"]
    await g.ev("tank.stick_rockets()")
    await h.wait(lambda s: s["rockets"] == rockets - 2, 5, "guest rockets fire on the host")
    await g.wait(lambda s: s["rockets"] == rockets - 2, 5, "guest mirrors rockets")

    # host drives, guest follows
    start_pos = (await h.state())["pos"]
    await h.ev("tank.set_stick_drive(Vector2(0, 1))")
    await h.wait(lambda s: dist(s["pos"], start_pos) > 2.0, 10, "host drives")
    await h.ev("tank.set_stick_drive(Vector2(0, 0))")
    await asyncio.sleep(2.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(dist(hs["pos"], gs["pos"]) < 1.0, "tank position out of sync by %.1fm" % dist(hs["pos"], gs["pos"]))

    # seat swap (guest asks), then the guest drives with stick and with tillers
    await g.ev("NetManager.request_seat_swap()")
    await h.wait(lambda s: not s["driver_is_host"], 5, "guest-requested swap on host")
    await g.wait(lambda s: not s["driver_is_host"] and s["i_drive"], 5, "swap on guest")
    start_pos = (await h.state())["pos"]
    await g.ev("tank.set_stick_drive(Vector2(0, -1))")
    await h.wait(lambda s: dist(s["pos"], start_pos) > 1.5, 10, "guest stick drives the tank")
    await g.ev("tank.set_stick_drive(Vector2(0, 0))")
    await h.wait(lambda s: s["driver_input"] == [0, 0], 5, "drive input released")
    await asyncio.sleep(2.0)
    start_pos = (await h.state())["pos"]
    end = time.monotonic() + 10
    while dist((await h.state())["pos"], start_pos) <= 1.5 and time.monotonic() < end:
        await g.ev('tank.cockpit["controls"]["tiller_l"].set("value", 1.0)')
        await g.ev('tank.cockpit["controls"]["tiller_r"].set("value", 1.0)')
        await asyncio.sleep(0.05)
    ctx.expect(dist((await h.state())["pos"], start_pos) > 1.5, "guest driver's tillers do not drive the tank")
    await g.ev('tank.cockpit["controls"]["tiller_l"].set("value", 0.0)')
    await g.ev('tank.cockpit["controls"]["tiller_r"].set("value", 0.0)')
    await h.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: s["driver_is_host"] and not s["i_drive"], 5, "host swaps back")

    # damage, death, restart pulled by the guest
    await h.ev("Game.damage_player(30.0)")
    hp = (await h.state())["hp"]
    await g.wait(lambda s: abs(s["hp"] - hp) < 8 and s["alive"], 5, "damage mirrored")
    await h.ev("Game.add_score(123)")
    score = (await h.state())["score"]
    await g.wait(lambda s: s["score"] == score, 5, "score mirrored")
    await h.ev("Game.set_wave(4)")
    await g.wait(lambda s: s["wave"] == 4, 5, "wave mirrored")
    await h.ev("Game.damage_player(999.0)")
    await g.wait(lambda s: not s["alive"], 5, "death mirrored")
    await g.ev("Game.restart()")   # gunner pulls the roof handle
    await h.wait(lambda s: s["alive"] and s["hp"] > 90, 6, "guest's restart handle restarts the run")
    await g.wait(lambda s: s["alive"] and s["hp"] > 90, 6, "guest alive again")

    # enemies replicate
    await h.ev("NetManager.host_add_bots(3)")
    n = (await h.state())["enemies"] + (await h.state())["planes"]
    await g.wait(lambda s: s["replicas"] == n, 8, "guest has %d enemy replicas" % n)


async def lan_coop(ctx):
    h, g = await pair(ctx, "coop", mut="lowg", diff=2)
    ctx.expect((await g.state())["transport"] == ENET, "expected LAN transport")
    await coop_play(ctx, h, g)


async def relay_coop(ctx):
    h, g = await pair(ctx, "coop", guest_lan=False, level="town", mut="lowg", diff=2)
    ctx.expect((await g.state())["transport"] == RELAY, "expected relay transport")
    await coop_play(ctx, h, g)


BOSS = 'main.get_tree().get_first_node_in_group("level_boss")'


async def poll(ctx, game, expr, ok, timeout, what):
    end = time.monotonic() + timeout
    while True:
        v = await game.ev(expr)
        if ok(v):
            return v
        if time.monotonic() > end:
            ctx.expect(False, "%s (last: %r)" % (what, v))
            return v
        await asyncio.sleep(0.1)


async def coop_boss(ctx, guest_lan):
    """Co-op has one boss: the guest sees the host's hunt, fall and come back."""
    h, g = await pair(ctx, "coop", guest_lan=guest_lan, level="babyroom")
    at = "[%s.global_position.x, %s.global_position.z]" % (BOSS, BOSS)
    await h.ev(BOSS + '.set("_wake", 0.0)')
    # somewhere the guest's own copy would never have walked to
    await h.ev(BOSS + '.set("global_position", Vector3(-55, 0, -30))')
    end = time.monotonic() + 8
    gap = 999.0
    while gap > 2.0 and time.monotonic() < end:
        gap = dist(await h.ev(at), await g.ev(at))
        await asyncio.sleep(0.2)
    ctx.expect(gap <= 2.0, "guest's boss is %.1f m from the host's" % gap)
    await g.ev(BOSS + '.take_damage(99999.0, Vector3(0, 0, 0))')
    await asyncio.sleep(0.5)
    ctx.expect(not await g.ev(BOSS + '._dead'), "the guest's copy fell without the host's")
    await h.ev(BOSS + '.take_damage(99999.0, Vector3(0, 0, 0))')
    await poll(ctx, g, BOSS + '._dead', bool, 6, "guest does not see the boss fall")
    score = (await h.state())["score"]
    await g.wait(lambda s: s["score"] == score, 5, "boss score mirrored once")
    # the partner's restart handle only counts once the tank is destroyed
    await h.ev("Game.damage_player(999.0)")
    await g.wait(lambda s: not s["alive"], 5, "death mirrored")
    await g.ev("Game.restart()")
    await poll(ctx, h, BOSS + '._dead', lambda v: v is False, 6, "restart does not revive the host's boss")
    await poll(ctx, g, BOSS + '._dead', lambda v: v is False, 6, "restart does not revive the guest's boss")


async def lan_boss(ctx):
    await coop_boss(ctx, True)


async def relay_boss(ctx):
    await coop_boss(ctx, False)


async def versus_play(ctx, h, g, hv, gv):
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE[gv], 8, "host sees a %s opponent" % gv)
    await g.wait(lambda s: s["remote"] == REMOTE_TYPE[hv], 8, "guest sees a %s opponent" % hv)
    await h.wait(lambda s: s["round_active"], 5, "host round")
    await g.wait(lambda s: s["round_active"], 5, "guest round")
    await asyncio.sleep(1.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(dist(hs["remote_pos"], gs["pos"]) < 4.0, "host's replica is %.0fm from the guest" % dist(hs["remote_pos"], gs["pos"]))
    ctx.expect(dist(gs["remote_pos"], hs["pos"]) < 4.0, "guest's replica is %.0fm from the host" % dist(gs["remote_pos"], hs["pos"]))
    ctx.expect(dist(hs["pos"], gs["pos"]) > 20.0, "both players spawned on top of each other")
    # a visual-only copy of a shot must not explode inside the shooter's replica
    await h.ev("tank.stick_fire()")
    await asyncio.sleep(0.25)
    ctx.expect((await g.state())["shots"] > 0, "guest never sees the host's shell in flight")
    # hits are detected by the shooter against the replica
    await g.ev("NetManager.remote_vehicle.take_damage(20.0, Vector3(0, 0, 0))")
    await h.wait(lambda s: s["hp"] < 85, 5, "guest's hit damages the host")
    await h.ev("NetManager.remote_vehicle.take_damage(20.0, Vector3(0, 0, 0))")
    await g.wait(lambda s: s["hp"] < 85, 5, "host's hit damages the guest")
    for n in (1, 2):
        await h.wait(lambda s: s["alive"], 10, "host alive before kill %d" % n)
        await g.ev("NetManager.remote_vehicle.take_damage(500.0, Vector3(0, 0, 0))")
        await g.wait(lambda s: s["my_kills"] == n, 6, "guest credited kill %d" % n)
        await h.wait(lambda s: s["their_kills"] == n, 6, "host counts death %d" % n)
        await h.wait(lambda s: s["alive"], 10, "host respawns")
        await asyncio.sleep(1.0)
        hs, gs = await h.state(), await g.state()
        ctx.expect(hs["remote"] == REMOTE_TYPE[gv], "host lost the opponent replica after dying")
        ctx.expect(gs["remote"] == REMOTE_TYPE[hv], "guest lost the opponent replica after the host respawned")
    await g.ev("Game.damage_player(999.0)")
    await h.wait(lambda s: s["my_kills"] == 1, 6, "host credited a kill")
    await g.wait(lambda s: s["alive"], 10, "guest respawns")
    await asyncio.sleep(1.5)
    hs, gs = await h.state(), await g.state()
    ctx.expect(dist(hs["pos"], gs["pos"]) > 20.0, "guest respawned on top of the host")
    ctx.expect(gs["remote"] == REMOTE_TYPE[hv] and hs["remote"] == REMOTE_TYPE[gv], "replica missing after guest respawn")
    await h.ev('Game.set("round_left", 0.5)')
    await h.wait(lambda s: not s["round_active"], 6, "host round ends")
    await g.wait(lambda s: not s["round_active"], 6, "guest round ends")
    hs, gs = await h.state(), await g.state()
    ctx.expect(hs["my_kills"] == gs["their_kills"] and hs["their_kills"] == gs["my_kills"],
               "tally disagrees: host %s-%s guest %s-%s" % (hs["my_kills"], hs["their_kills"], gs["my_kills"], gs["their_kills"]))


async def lan_versus(ctx):
    h, g = await pair(ctx, "versus", host_vehicle="tank", guest_vehicle="jeep")
    await versus_play(ctx, h, g, "tank", "jeep")


async def relay_versus(ctx):
    h, g = await pair(ctx, "versus", guest_lan=False, host_vehicle="jeep", guest_vehicle="tank")
    await versus_play(ctx, h, g, "jeep", "tank")


async def versus_plane(ctx):
    h, g = await pair(ctx, "versus", host_vehicle="plane", guest_vehicle="boat")
    await asyncio.sleep(2.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(hs["alive"] and hs["pos"][1] > 30, "host plane was put on the ground at round start: y=%.1f" % hs["pos"][1])
    ctx.expect(dist(hs["pos"], gs["pos"]) > 5.0, "boat and plane overlap")
    # one death each, counted once on both sides
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["boat"], 8, "boat replica")
    await g.wait(lambda s: s["remote"] == REMOTE_TYPE["plane"], 8, "plane replica")
    await g.ev("NetManager.remote_vehicle.take_damage(500.0, Vector3(0, 0, 0))")
    await g.wait(lambda s: s["my_kills"] == 1, 6, "boat credited with the plane")
    await h.ev("NetManager.remote_vehicle.take_damage(500.0, Vector3(0, 0, 0))")
    await h.wait(lambda s: s["my_kills"] == 1, 6, "plane credited with the boat")
    await asyncio.sleep(5.0)          # past both respawns
    hs, gs = await h.state(), await g.state()
    counts = (hs["my_kills"], hs["their_kills"], gs["my_kills"], gs["their_kills"])
    ctx.expect(counts == (1, 1, 1, 1), "plane/boat deaths miscounted: %s" % (counts,))
    ctx.expect(hs["alive"] and gs["alive"], "plane or boat did not respawn")
    await g.quit_to_menu()
    await g.join(vehicle="plane")
    await g.wait(joined(VERSUS), 20, "plane guest joined")
    await asyncio.sleep(2.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(gs["alive"] and gs["pos"][1] > 30, "guest plane was put on the ground at round start: y=%.1f" % gs["pos"][1])
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["plane"], 8, "host rebuilds the replica for the new vehicle")


async def rejoin(ctx, guest_lan):
    h, g = await pair(ctx, "coop", guest_lan=guest_lan)
    await g.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: s["i_drive"], 5, "guest drives")
    await g.ev("tank.set_stick_drive(Vector2(0, 1))")
    await h.wait(lambda s: s["driver_input"] != [0, 0], 5, "drive input arrives")
    await g.quit_to_menu()
    await h.wait(lambda s: not s["has_player"], 8, "host notices the guest left")
    s = await h.state()
    ctx.expect(s["driver_input"] == [0, 0], "departed guest's drive input stays latched")
    ctx.expect(s["driver_is_host"] and s["i_drive"], "host is left without the driver seat after the guest leaves")
    ctx.expect(await h.ev('tank.cockpit["controls"]["tiller_l"].get("enabled")'), "host tillers stay disabled")
    ctx.expect(not s["crew_avatar"] and s["peer_name"] == "", "departed guest still shown: avatar=%s name=%r" % (s["crew_avatar"], s["peer_name"]))
    builds = s["world_builds"]
    await h.ev("tank.quick_start()")
    await h.wait(lambda s: s["engine"], 8, "engine start")
    for n in (1, 2):
        await g.join()
        await g.wait(joined(COOP), 20, "rejoin %d" % n)
        await h.wait(lambda s: s["has_player"], 10, "host sees rejoin %d" % n)
        await g.wait(lambda s: s["driver_is_host"] and s["puppet"], 5, "seats reset on rejoin")
        ctx.expect((await h.state())["world_builds"] == builds, "rejoin rebuilt the host's level")
        await g.ev("tank.set_stick_turret(Vector2(1, 0))")
        t = (await h.state())["turret"]
        await h.wait(lambda s: abs(s["turret"] - t) > 0.2, 8, "gunner aim works after rejoin %d" % n)
        if n == 1:
            await g.quit_to_menu()
            await h.wait(lambda s: not s["has_player"], 8, "host notices guest left again")


async def lan_rejoin(ctx):
    await rejoin(ctx, True)


async def relay_rejoin(ctx):
    await rejoin(ctx, False)


async def versus_rejoin(ctx):
    h, g = await pair(ctx, "versus", guest_vehicle="jeep")
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["jeep"], 8, "jeep replica")
    await g.quit_to_menu()
    await h.wait(lambda s: not s["has_player"] and s["remote"] == -1, 8, "departed opponent's vehicle is removed")
    await g.join(vehicle="boat")
    await g.wait(joined(VERSUS), 20, "rejoined")
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["boat"], 8, "replica matches the new vehicle")
    await g.wait(lambda s: s["round_active"] and s["my_kills"] == 0, 8, "fresh round for the rejoiner")


async def host_quits(ctx, guest_lan):
    h, g = await pair(ctx, "coop", guest_lan=guest_lan)
    await h.quit_to_menu()
    s = await g.wait(lambda s: s["state"] == "menu" and s["has_menu"], 10, "guest returns to the hangar")
    ctx.expect("host left" in s["notice"], "no in-headset notice that the host left: %r" % s["notice"])
    ctx.expect(not s["client"] and not s["hosting"], "guest still thinks it is in a session")
    ctx.expect("host" in s["status"].lower(), "hangar does not say why the session ended: %r" % s["status"])
    # and the roles can reverse: the old guest hosts, the old host joins
    await g.host("coop")
    await g.calm()
    if not guest_lan:
        await g.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 12, "new host on the relay")
    await h.join()
    await h.wait(joined(COOP), 20, "old host joins the old guest")
    await g.wait(lambda s: s["has_player"], 10, "new host sees the player")


async def lan_host_quits(ctx):
    await host_quits(ctx, True)


async def relay_host_quits(ctx):
    await host_quits(ctx, False)


async def guest_quits_and_hosts(ctx):
    h, g = await pair(ctx, "coop")
    await g.quit_to_menu()
    await h.quit_to_menu()
    await g.host("versus")
    await h.join()
    await h.wait(joined(VERSUS), 20, "roles reversed")
    await g.wait(lambda s: s["has_player"], 10, "new host sees the player")


async def lan_late_join(ctx):
    """The guest presses JOIN long after the host's LAN window; no internet."""
    dead = "ws://127.0.0.1:9/ws"
    h = await ctx.game("host", relay_url=dead)
    g = await ctx.game("guest", relay_url=dead)
    await h.host("coop")
    await h.calm()
    await asyncio.sleep(12)
    s = await h.state()
    ctx.expect(s["hosting"], "host stopped hosting while waiting for a player")
    await g.join()
    await g.wait(joined(COOP), 20, "late guest still finds the LAN host")
    await h.wait(lambda s: s["has_player"], 10, "host sees the late guest")


async def join_no_host(ctx):
    """JOIN with nobody around: become the host, reachable over relay and LAN."""
    a = await ctx.game("first")
    await a.join()
    s = await a.wait(lambda s: s["state"] == "playing", 20, "first joiner gets a game")
    ctx.expect(s["hosting"] and s["mode"] == COOP, "first joiner should host co-op: hosting=%s mode=%s" % (s["hosting"], s["mode"]))
    b = await ctx.game("second")
    await b.join()
    await b.wait(joined(COOP), 20, "second joiner lands in the first one's game")
    await a.wait(lambda s: s["has_player"], 10, "first sees second")


async def join_then_host(ctx):
    """Friend presses JOIN first, then you press HOST: they must still meet."""
    a = await ctx.game("joiner", lan=False)
    await a.join()
    await a.wait(lambda s: s["state"] == "playing" and s["hosting"], 20, "early joiner hosts for now")
    await a.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 10, "and is in the room")
    b = await ctx.game("host")
    await b.host("coop", level="town")
    await b.calm()
    await a.wait(lambda s: s["client"] and s["state"] == "playing" and s["level"] == "town", 30, "joiner moves to the host's game")
    await b.wait(lambda s: s["has_player"] and s["hosting"] and s["level"] == "town", 10, "host has the player")


async def repeated_join(ctx):
    h = await ctx.game("host")
    g = await ctx.game("guest")
    for _ in range(3):
        await g.join()
        await asyncio.sleep(0.4)
    await g.press("mode:coop", "start")          # changes their mind: own game
    await g.wait(lambda s: s["state"] == "playing", 10, "started own game")
    await g.quit_to_menu()
    for _ in range(3):
        await g.join()
        await asyncio.sleep(0.3)
    await g.press("mode:solo", "start")
    await g.wait(lambda s: s["state"] == "playing", 10, "solo start")
    builds = (await g.state())["world_builds"]
    await asyncio.sleep(9)                        # past the LAN window
    s = await g.state()
    ctx.expect(s["world_builds"] == builds and not s["client"] and not s["hosting"] and not s["searching"],
               "abandoned JOIN still connected later: builds %d->%d client=%s hosting=%s" % (builds, s["world_builds"], s["client"], s["hosting"]))
    await g.quit_to_menu()
    for _ in range(3):
        await g.join()
        await asyncio.sleep(0.3)
    await h.host("coop")
    await h.calm()
    await g.wait(joined(COOP), 20, "joined after repeated presses")
    await asyncio.sleep(2)
    n = (await g.state())["world_builds"] - builds
    ctx.expect(n == 1, "one join built the level %d times" % n)


async def relay_down_join(ctx):
    """JOIN with no host and no internet must end with a readable message."""
    g = await ctx.game("guest", relay_url="ws://127.0.0.1:9/ws")
    await g.join()
    await g.wait(lambda s: "reconnect" in s["status"], 20, "progress is reported")
    s = await g.wait(lambda s: "lost" in s["status"] or "reach" in s["status"], 90, "gives up with a message")
    ctx.expect(s["state"] == "menu" and not s["client"] and not s["hosting"], "left half-connected: %s" % s)


async def pause_join(ctx):
    h = await ctx.game("host")
    g = await ctx.game("guest")
    await h.host("coop")
    await h.calm()
    await g.solo()
    await g.pause()
    await g.press("mode:join")
    await g.wait(lambda s: "earch" in s["status"] or s["client"], 5, "search status is visible")
    s = await g.wait(joined(COOP), 20, "joined from the pause board")
    ctx.expect(not s["paused"] and s["boards"] == 0, "pause board left over: paused=%s boards=%d" % (s["paused"], s["boards"]))


async def pause_menu(ctx):
    """Pause, then START: resume, swap vehicle, or change level without dropping anyone."""
    h, g = await pair(ctx, "coop", guest_lan=ctx.name.endswith("lan"))
    builds_h, builds_g = (await h.state())["world_builds"], (await g.state())["world_builds"]
    for p in (h, g):
        await p.pause()
        await p.press("start")
        await asyncio.sleep(1.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(hs["has_player"] and gs["client"], "pause+START dropped the session")
    ctx.expect((hs["world_builds"], gs["world_builds"]) == (builds_h, builds_g), "pause+START rebuilt the level")
    # guest has the pause board open while the host changes the battlefield
    await g.pause()
    await h.pause()
    await h.press("level:castle", "start")
    await h.wait(lambda s: s["level"] == "castle" and s["has_player"], 10, "host changes level and keeps the guest")
    s = await g.wait(lambda s: s["level"] == "castle" and s["client"], 10, "guest follows")
    ctx.expect(not s["paused"] and s["boards"] == 0, "stale pause board on guest: paused=%s boards=%d" % (s["paused"], s["boards"]))
    await g.wait(lambda s: s["puppet"], 5, "guest is gunner in the new level")
    await h.calm()
    await g.ev("tank.stick_fire()")
    await h.wait(lambda s: not s["loaded"] or s["ammo"] < 40, 6, "gunner still works after level change")
    # host goes solo: the guest must be released, not left in a frozen world
    await h.pause()
    await h.press("mode:solo", "start")
    await h.wait(lambda s: not s["hosting"] and s["state"] == "playing", 10, "host is solo")
    await g.wait(lambda s: s["state"] == "menu" and not s["client"], 10, "guest released")


async def pause_solo(ctx):
    """Choosing SOLO on the pause board must end the session, from either side."""
    for mode, guest_lan in (("coop", True), ("versus", False)):
        h = await ctx.game(mode + "-host")
        g = await ctx.game(mode + "-guest", lan=guest_lan)
        await h.host(mode)
        await h.calm()
        if not guest_lan:
            await h.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 12, "host on relay")
        await g.join()
        await g.wait(joined(COOP if mode == "coop" else VERSUS), 20, "joined")
        await h.wait(lambda s: s["has_player"], 10, "host sees guest")
        # guest goes solo
        await g.pause()
        await g.press("mode:solo", "start")
        await g.wait(lambda s: s["state"] == "playing" and not s["client"] and not s["hosting"], 10, "guest is solo (%s)" % mode)
        await h.wait(lambda s: not s["has_player"] and s["hosting"], 10, "host sees the guest leave (%s)" % mode)
        # and comes back through the pause board
        await g.pause()
        await g.press("mode:join")
        await g.wait(joined(COOP if mode == "coop" else VERSUS), 25, "rejoin from pause (%s)" % mode)
        await h.wait(lambda s: s["has_player"], 10, "host sees guest again")
        # a guest changing only the time of day keeps the connection
        builds = (await g.state())["world_builds"]
        await g.pause()
        await g.press("timecycle", "start")
        await asyncio.sleep(1.0)
        s = await g.state()
        ctx.expect(s["client"] and not s["hosting"] and s["world_builds"] == builds + 1,
                   "guest time change dropped the session: client=%s hosting=%s" % (s["client"], s["hosting"]))
        await h.wait(lambda s: s["has_player"], 5, "host still has the guest")
        # host goes solo: guest released, host no longer a session
        await h.pause()
        await h.press("mode:solo", "start")
        await h.wait(lambda s: s["state"] == "playing" and not s["hosting"] and not s["client"], 10, "host is solo (%s)" % mode)
        await g.wait(lambda s: s["state"] == "menu" and not s["client"], 15, "guest released (%s)" % mode)


async def versus_level_change(ctx):
    h, g = await pair(ctx, "versus")
    await h.pause()
    await h.press("level:town", "start")
    await g.wait(lambda s: s["level"] == "town" and s["client"], 10, "guest follows")
    await asyncio.sleep(2)
    await h.wait(lambda s: s["remote"] == 0, 6, "host still sees the opponent after a level change")
    await g.wait(lambda s: s["remote"] == 0, 6, "guest still sees the opponent after a level change")
    await h.ev('NetManager.host_change_session(1, "outdoor", 1, "")')
    await g.wait(lambda s: s["mode"] == COOP and s.get("puppet"), 10, "guest follows into co-op")
    await h.wait(lambda s: s["has_player"], 5, "still linked")


async def relay_socket_drop(ctx):
    h, g = await pair(ctx, "coop", guest_lan=False)
    builds = (await g.state())["world_builds"]
    await g.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: s["i_drive"], 5, "guest drives")
    ctx.relay.drop(host=False)
    await g.wait(lambda s: "reconnect" in s["notice"], 8, "guest told it is reconnecting")
    await h.wait(lambda s: s["driver_is_host"] and s["driver_input"] == [0, 0], 8, "host takes the tank back when the guest drops")
    await h.wait(lambda s: "left" in s["notice"] or "joined" in s["notice"], 8, "host told about the drop")
    await h.wait(lambda s: s["has_player"], 20, "guest reconnects")
    await g.wait(lambda s: s["has_player"] and s["driver_is_host"] and s["puppet"], 10, "seats agree after reconnect")
    ctx.expect((await g.state())["world_builds"] == builds, "reconnect rebuilt the guest's level")
    await h.ev("tank.quick_start()")
    await h.wait(lambda s: s["engine"], 8, "engine start")
    t = (await h.state())["turret"]
    await g.ev("tank.set_stick_turret(Vector2(1, 0))")
    await h.wait(lambda s: abs(s["turret"] - t) > 0.2, 8, "gunner works after reconnect")
    # the host's socket drops: guest is released with a reason, host plays on
    builds = (await h.state())["world_builds"]
    ctx.relay.drop(host=True)
    s = await g.wait(lambda s: s["state"] == "menu" and not s["client"], 15, "guest released when the host drops")
    ctx.expect("host" in s["status"].lower(), "no reason shown: %r" % s["status"])
    ctx.expect("host left" in s["notice"], "no in-headset notice: %r" % s["notice"])
    await h.wait(lambda s: "link lost" in s["notice"], 8, "host told its online link dropped")
    s = await h.state()
    ctx.expect(s["state"] == "playing" and s["hosting"] and s["world_builds"] == builds, "host did not keep playing: %s" % s)
    await h.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 20, "host is back on the relay")
    await g.join()
    await g.wait(joined(COOP), 20, "guest gets back in")
    await h.wait(lambda s: s["has_player"], 10, "host sees the guest again")


async def relay_outage(ctx):
    """The relay goes away for good while a guest is playing."""
    h, g = await pair(ctx, "coop", guest_lan=False)
    ctx.relay.refuse = True
    ctx.relay.drop(host=False)
    s = await g.wait(lambda s: s["state"] == "menu" and not s["client"], 90, "guest is not left in a frozen world")
    ctx.expect("lost" in s["status"] or "reach" in s["status"], "no reason shown: %r" % s["status"])
    ctx.expect((await h.state())["state"] == "playing", "host was thrown out")


async def relay_occupied(ctx):
    """Somebody else already hosts the online room when this player presses HOST."""
    a = await ctx.game("other")
    await a.host("coop")
    await a.calm()
    await a.wait(lambda s: any(m["host"] for m in ctx.relay.members()), 12, "first host on relay")
    b = await ctx.game("host", lan=False)
    await b.host("versus", level="town")
    await b.calm()
    builds = (await b.state())["world_builds"]
    await b.wait(lambda s: "taken" in s["notice"], 12, "in-headset notice that the online room is taken")
    await asyncio.sleep(9)
    s = await b.state()
    ctx.expect(s["state"] == "playing" and s["hosting"] and s["mode"] == VERSUS and s["world_builds"] == builds,
               "second host was thrown out of its own game: state=%s hosting=%s mode=%s" % (s["state"], s["hosting"], s["mode"]))


async def relay_full(ctx):
    h, g = await pair(ctx, "coop", guest_lan=False)
    c = await ctx.game("third", lan=False)
    await c.join()
    s = await c.wait(lambda s: "full" in s["status"], 20, "third player told the room is full")
    ctx.expect(s["state"] == "menu" and not s["client"], "third player left half-connected")
    ctx.expect((await h.state())["has_player"] and (await g.state())["client"], "existing game disturbed")


async def coop_power(ctx, guest_lan):
    """Whoever holds the gunner seat is told when the turret has no power, and
    a driver on either headset can switch it on."""
    h, g = await pair(ctx, "coop", guest_lan=guest_lan)
    await g.wait(lambda s: "BATTERY" in s["hint"], 5, "gunner hint")
    # seats swapped before anyone powered up: now the host is the gunner
    await g.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: s["i_drive"], 5, "guest drives")
    await h.wait(lambda s: "BATTERY" in s["hint"], 5, "host-as-gunner gets the hint")
    await g.wait(lambda s: s["hint"] == "", 5, "the driver has no gunner hint")
    await g.ev('tank.cockpit["controls"]["battery"].flip()')
    await h.wait(lambda s: s["battery"] and s["hint"] == "", 5, "guest driver's battery switch powers the tank")
    t = (await h.state())["turret"]
    await h.ev("tank.set_stick_turret(Vector2(1, 0))")
    await h.wait(lambda s: abs(s["turret"] - t) > 0.2, 8, "host gunner can turn the turret")
    await h.ev("tank.set_stick_turret(Vector2(0, 0))")
    await g.ev('tank.cockpit["controls"]["battery"].flip()')
    await h.wait(lambda s: not s["battery"] and "BATTERY" in s["hint"], 5, "and switches it off again")
    # back to host-drives: the guest mirrors the host's switch
    await h.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: not s["i_drive"] and "BATTERY" in s["hint"], 5, "guest gunner again")
    await h.ev('tank.cockpit["controls"]["battery"].flip()')
    await g.wait(lambda s: s["battery"] and s["hint"] == "", 5, "guest sees the power come on")
    # a powered tank stays powered when the guest takes the driver seat
    await g.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: s["i_drive"], 5, "guest drives again")
    await asyncio.sleep(1.5)
    ctx.expect((await h.state())["battery"] and (await g.state())["battery"], "seat swap cut the power")
    # the guest rebuilding its own copy (time of day) must not take the seat back
    builds = (await g.state())["world_builds"]
    await g.pause()
    await g.press("timecycle", "start")
    await g.wait(lambda s: s["world_builds"] == builds + 1 and s["battery"], 10, "guest rebuilds, power mirrored")
    await asyncio.sleep(1.0)
    hs, gs = await h.state(), await g.state()
    ctx.expect(gs["i_drive"] and not hs["i_drive"],
               "seats disagree after a guest rebuild: host drives=%s guest drives=%s" % (hs["i_drive"], gs["i_drive"]))
    ctx.expect(hs["battery"], "guest rebuild cut the host's power")
    # coaching off: the hint only appears once the gunner tries to aim
    await h.ev("NetManager.request_seat_swap()")
    await g.wait(lambda s: not s["i_drive"], 5, "guest gunner once more")
    await g.ev('Game.set("help_on", false)')
    await h.ev('tank.cockpit["controls"]["battery"].flip()')
    await g.wait(lambda s: not s["battery"], 5, "power off")
    await asyncio.sleep(0.5)
    ctx.expect((await g.state())["hint"] == "", "veteran mode shows the hint unasked")
    await g.ev("tank.set_stick_turret(Vector2(1, 0))")
    await g.wait(lambda s: "BATTERY" in s["hint"], 5, "veteran mode explains a dead turret")


async def lan_coop_power(ctx):
    await coop_power(ctx, True)


async def relay_coop_power(ctx):
    await coop_power(ctx, False)


async def guest_kills_host(ctx, h, g, total):
    await h.wait(lambda s: s["alive"], 10, "host alive before death %d" % total)
    await g.ev("NetManager.remote_vehicle.take_damage(500.0, Vector3(0, 0, 0))")
    await g.wait(lambda s: s["my_kills"] == total, 6, "guest credited kill %d" % total)
    await h.wait(lambda s: s["their_kills"] == total, 6, "host counts death %d" % total)


async def match_flow(ctx, guest_lan):
    """First to 5 ends the match, both see the result, a new one starts."""
    h, g = await pair(ctx, "versus", guest_lan=guest_lan, host_vehicle="tank", guest_vehicle="jeep")
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["jeep"], 8, "replica")
    await g.wait(lambda s: s["remote"] == REMOTE_TYPE["tank"], 8, "replica")
    # one death the other way, so the two views of the score differ
    await g.ev("Game.damage_player(999.0)")
    await h.wait(lambda s: s["my_kills"] == 1, 6, "host credited a kill")
    await g.wait(lambda s: s["their_kills"] == 1 and s["my_kills"] == 0, 6, "guest mirrors it")
    await asyncio.sleep(1.0)
    ctx.expect((await h.state())["my_kills"] == 1, "one death scored more than once")
    await g.ev("Game.restart()")
    for n in range(1, 5):
        await guest_kills_host(ctx, h, g, n)
        await h.ev("Game.restart()")
    # changing vehicle mid-match keeps the score
    await g.pause()
    await g.ev('menu.set("sel_vehicle", %d)' % VEHICLE_INDEX["boat"])
    await g.press("start")
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["boat"], 10, "host sees the new vehicle")
    await g.wait(lambda s: s["my_kills"] == 4 and s["their_kills"] == 1 and s["round_active"], 8, "score survives a vehicle swap")
    ctx.expect(not (await h.state())["match_over"], "match ended before anyone reached 5")

    await guest_kills_host(ctx, h, g, 5)
    hs = await h.wait(lambda s: s["match_over"] and s["board"], 6, "host result board")
    gs = await g.wait(lambda s: s["match_over"] and s["board"], 6, "guest result board")
    ctx.expect("YOU LOSE" in hs["board"] and "YOU WIN" in gs["board"], "boards: host %r guest %r" % (hs["board"], gs["board"]))
    for s, who, you, them in ((hs, "host", 1, 5), (gs, "guest", 5, 1)):
        ctx.expect("%s  %d" % (s["name"], you) in s["board"] and "%s  %d" % (s["peer_name"], them) in s["board"],
                   "%s board has the wrong score: %r" % (who, s["board"]))
        ctx.expect("NEXT MATCH IN" in s["board"], "%s board has no countdown: %r" % (who, s["board"]))
        ctx.expect(not s["round_active"], "%s clock still running after the result" % who)
    # nothing counts between matches
    await h.wait(lambda s: s["alive"], 10, "host respawns during the break")
    await g.ev("NetManager.remote_vehicle.take_damage(500.0, Vector3(0, 0, 0))")
    await asyncio.sleep(0.6)
    hs, gs = await h.state(), await g.state()
    ctx.expect(hs["alive"] and hs["hp"] > 99, "damage landed between matches")
    ctx.expect((gs["my_kills"], gs["their_kills"]) == (5, 1), "score changed between matches")

    fresh = lambda s: (not s["match_over"] and s["board"] == "" and s["round_active"] and s["alive"]
                       and s["hp"] > 99 and s["my_kills"] == 0 and s["their_kills"] == 0 and s["round_left"] > 290)
    await h.wait(fresh, 15, "host starts the next match")
    await g.wait(fresh, 6, "guest follows into the next match")
    await asyncio.sleep(1.5)
    hs, gs = await h.state(), await g.state()
    ctx.expect(dist(hs["pos"], gs["pos"]) > 20.0, "players not back at their spawns")
    ctx.expect(hs["remote"] == REMOTE_TYPE["boat"] and gs["remote"] == REMOTE_TYPE["tank"], "replica missing in the new match")

    # the clock running out ends a match too; level scores are a draw
    await h.ev('Game.set("round_left", 0.5)')
    await h.wait(lambda s: s["match_over"] and "DRAW" in s["board"], 6, "host draw board")
    await g.wait(lambda s: s["match_over"] and "DRAW" in s["board"], 6, "guest draw board")
    # the opponent leaves during the countdown
    await g.quit_to_menu()
    ctx.expect((await g.state())["board"] == "", "result board followed the guest to the hangar")
    await h.wait(lambda s: not s["has_player"] and not s["match_over"] and s["board"] == "", 8, "host drops the board")
    await h.wait(lambda s: "left" in s["notice"], 5, "host told the opponent left")
    await g.join()
    await g.wait(joined(VERSUS), 20, "rejoined")
    await g.wait(fresh, 10, "a fresh match for the rejoiner")


async def lan_match(ctx):
    await match_flow(ctx, True)


async def relay_match(ctx):
    await match_flow(ctx, False)


async def team_match(ctx):
    h, g = await pair(ctx, "versus")
    await h.wait(lambda s: s["remote"] == REMOTE_TYPE["tank"], 8, "replica")
    await g.wait(lambda s: s["remote"] == REMOTE_TYPE["tank"], 8, "replica")
    await guest_kills_host(ctx, h, g, 1)
    await h.ev("NetManager.host_set_team_mode(true)")
    await g.wait(lambda s: s["team_mode"] and s["blue"] == 1 and s["red"] == 0, 6, "earlier kills carry into team scores")
    await h.ev("Game.restart()")
    for n in range(2, 6):
        await guest_kills_host(ctx, h, g, n)
        await h.ev("Game.restart()")
    hs = await h.wait(lambda s: s["match_over"] and s["board"], 6, "host board")
    gs = await g.wait(lambda s: s["match_over"] and s["board"], 6, "guest board")
    for s, who in ((hs, "host"), (gs, "guest")):
        ctx.expect("BLUE WINS" in s["board"] and (s["red"], s["blue"]) == (0, 5),
                   "%s team result wrong: %r %s-%s" % (who, s["board"], s["red"], s["blue"]))


async def relay_hostless_room(ctx):
    """The host has gone but a guest socket is still sitting in the room."""
    old_host = await connect(ctx.relay_url + "/main")
    lingering = await connect(ctx.relay_url + "/main")
    await old_host.close()
    for _ in range(50):
        if not any(m["host"] for m in ctx.relay.members()):
            break
        await asyncio.sleep(0.1)
    a = await ctx.game("first", lan=False)
    await a.join()
    await a.wait(lambda s: s["state"] == "playing" and s["hosting"], 20, "next arrival becomes the host")
    b = await ctx.game("second")
    await b.join()
    await b.wait(joined(COOP), 25, "and the one after joins them")
    await a.wait(lambda s: s["has_player"], 10, "host has the player")
    await lingering.close()


SCENARIOS = {
    "lan_coop": lan_coop, "relay_coop": relay_coop,
    "lan_versus": lan_versus, "relay_versus": relay_versus, "versus_plane": versus_plane,
    "lan_rejoin": lan_rejoin, "relay_rejoin": relay_rejoin, "versus_rejoin": versus_rejoin,
    "lan_boss": lan_boss, "relay_boss": relay_boss,
    "lan_host_quits": lan_host_quits, "relay_host_quits": relay_host_quits,
    "guest_quits_and_hosts": guest_quits_and_hosts,
    "lan_late_join": lan_late_join, "join_no_host": join_no_host, "join_then_host": join_then_host,
    "repeated_join": repeated_join, "relay_down_join": relay_down_join,
    "pause_join": pause_join, "pause_menu_lan": pause_menu, "pause_menu_relay": pause_menu,
    "pause_solo": pause_solo,
    "versus_level_change": versus_level_change,
    "relay_socket_drop": relay_socket_drop, "relay_outage": relay_outage,
    "relay_occupied": relay_occupied, "relay_full": relay_full,
    "relay_hostless_room": relay_hostless_room,
    "lan_coop_power": lan_coop_power, "relay_coop_power": relay_coop_power,
    "lan_match": lan_match, "relay_match": relay_match, "team_match": team_match,
}


async def run_one(godot, out, name):
    ctx = Ctx(godot, out, name)
    ctx.relay_url = await ctx.relay.start()
    start = time.time()
    try:
        await asyncio.wait_for(SCENARIOS[name](ctx), 240)
    except Fail as e:
        ctx.failures.append(str(e))
    except asyncio.TimeoutError:
        ctx.failures.append("scenario exceeded 240s")
    finally:
        for g in ctx.games:
            await g.stop()
        await ctx.relay.stop()
    for g in ctx.games:
        errs = g.errors() if g.proc else []
        if errs:
            ctx.failures.append("%s: %d error line(s), first: %s  (%s)" % (g.label, len(errs), errs[0][:220], g.log))
    print("%s  %s (%.0fs)" % ("FAIL" if ctx.failures else "PASS", name, time.time() - start), flush=True)
    for f in ctx.failures:
        print("        " + f, flush=True)
    return not ctx.failures


async def amain(args):
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    names = args.only.split(",") if args.only else list(SCENARIOS)
    gate = asyncio.Semaphore(args.jobs)

    async def gated(n):
        async with gate:
            return await run_one(args.godot, out, n)

    results = await asyncio.gather(*(gated(n) for n in names))
    print("\n%d/%d scenarios clean" % (sum(results), len(results)))
    return 0 if all(results) else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--godot", default=os.environ.get("GODOT", "godot"))
    ap.add_argument("--out", required=True, help="Directory for logs and isolated user data")
    ap.add_argument("--only", help="Comma-separated scenario names: " + ",".join(SCENARIOS))
    ap.add_argument("--jobs", type=int, default=1, help="Scenarios to run at once")
    args = ap.parse_args()
    if os.name == "nt" and Path(args.out).resolve().drive.lower() == "c:":
        ap.error("--out must be on a data volume, not C:")
    unknown = [n for n in (args.only.split(",") if args.only else []) if n not in SCENARIOS]
    if unknown:
        ap.error("unknown scenario(s): " + ",".join(unknown))
    return asyncio.run(amain(args))


if __name__ == "__main__":
    sys.exit(main())
