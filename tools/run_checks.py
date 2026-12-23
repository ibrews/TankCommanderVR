"""Run every headless check with one command and fail loudly.

    python tools/run_checks.py --godot <godot_console.exe> --out <data-volume dir>
    python tools/run_checks.py ... --only smoke,qa

Each check gets its own user-data dir, so saved tuning/autostart files from a
player's machine cannot change the scenario. A check fails on a non-zero exit,
a timeout, or any script error in its output (Godot exits 0 after most script
errors, so the exit code alone is not enough).
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

# name -> (script, scene, user args, timeout seconds)
CHECKS = {
    "smoke": ("tools/xr_interaction_smoke.gd", "scenes/xr_interaction_smoke.tscn", [], 120),
    "controls": ("tools/control_regression.gd", "scenes/control_regression.tscn", [], 120),
    "reach": ("tools/reach_audit.gd", "scenes/reach_audit.tscn", [], 120),
    "qa": ("scripts/gameplay_qa.gd", "scenes/gameplay_qa.tscn", [], 240),
    "fight": ("tools/fight_regression.gd", "tools/fight_regression.tscn", [], 300),
    "ui": ("tools/ui_regression.gd", "tools/ui_regression.tscn", [], 360),
    "chaos": ("tools/chaos_soak.gd", "tools/chaos_soak.tscn", [], 1500),
}

# Engine arguments for checks that need them. A fixed frame step makes the chaos
# soak replayable from its seed and lets it run faster than real time.
ENGINE_ARGS = {"chaos": ["--fixed-fps", "60"]}

# Lines that mean the game's own code broke.
BAD = re.compile(r"SCRIPT ERROR|Parse Error|Assertion failed|Invalid (get|set|call|access)|"
                 r"Attempt to call|previously freed|Division by zero|Stack overflow")
# Engine noise at shutdown that predates this runner and is tracked separately.
SHUTDOWN_NOISE = re.compile(r"ObjectDB instances leaked|resources still in use|RID.*leaked|"
                            r"Pages in use exist at exit|orphan StringName")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--godot", default=os.environ.get("GODOT", "godot"))
    ap.add_argument("--out", required=True, help="Directory for logs and isolated user data")
    ap.add_argument("--only", help="Comma-separated check names: " + ",".join([*CHECKS, "net", "worker"]))
    args = ap.parse_args()

    project = Path(__file__).resolve().parent.parent
    out = Path(args.out).resolve()
    if os.name == "nt" and out.drive.lower() == "c:":
        ap.error("--out must be on a data volume, not C:")
    out.mkdir(parents=True, exist_ok=True)
    every = list(CHECKS) + ["net", "worker"]
    names = args.only.split(",") if args.only else every
    unknown = [n for n in names if n not in every]
    if unknown:
        ap.error("unknown check(s): " + ",".join(unknown))

    failed = []
    for name in names:
        if name == "net":
            # two real processes per scenario; it has its own orchestrator
            start = time.time()
            code = subprocess.run([sys.executable, str(project / "tools/net_check.py"), "--godot", args.godot,
                                   "--out", str(out / "net"), "--jobs", "3"],
                                  stdout=(out / "net.log").open("w", encoding="utf-8"),
                                  stderr=subprocess.STDOUT).returncode
            print(f"{'PASS' if code == 0 else 'FAIL'}  net: exit={code} ({time.time() - start:.0f}s)  {out / 'net.log'}")
            if code:
                failed.append(name)
            continue
        if name == "worker":
            # the relay's room logic (multiplayer/worker.js), run locally in Node
            node = shutil.which("node")
            if not node:
                print("SKIP  worker: node not found")
                continue
            log = out / "worker.log"
            with log.open("w", encoding="utf-8") as fh:
                code = subprocess.run([node, str(project / "tools/worker_test.mjs")], stdout=fh,
                                      stderr=subprocess.STDOUT, timeout=60).returncode
            print(f"{'PASS' if code == 0 else 'FAIL'}  worker: exit={code}  {log}")
            if code:
                failed.append(name)
            continue
        script, scene, user_args, timeout = CHECKS[name]
        if not (project / scene).exists():
            print(f"SKIP  {name}: {scene} not present")
            continue
        profile = out / "profile" / name
        shutil.rmtree(profile, ignore_errors=True)
        profile.mkdir(parents=True)
        # Dead endpoints: checks must never reach the live relay or log store.
        env = dict(os.environ, APPDATA=str(profile), XDG_DATA_HOME=str(profile),
                   TCVR_RELAY_URL="ws://127.0.0.1:9/ws", TCVR_LOG_URL="http://127.0.0.1:9/logs")
        # --xr-mode off: otherwise Godot blocks on whatever OpenXR runtime the
        # machine has active when no headset is connected.
        cmd = [args.godot, "--headless", "--xr-mode", "off", *ENGINE_ARGS.get(name, []),
               "--path", str(project), scene]
        if user_args:
            cmd += ["--"] + user_args
        log = out / f"{name}.log"
        start = time.time()
        with log.open("w", encoding="utf-8", errors="replace") as fh:
            try:
                code = subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, env=env,
                                      timeout=timeout).returncode
            except subprocess.TimeoutExpired:
                code = "timeout"
        text = log.read_text(encoding="utf-8", errors="replace")
        errors = [l.strip() for l in text.splitlines() if BAD.search(l) and not SHUTDOWN_NOISE.search(l)]
        fails = [l.strip() for l in text.splitlines() if re.search(r"\bFAIL(ED)?\b", l)]
        ok = code == 0 and not errors and not fails
        print(f"{'PASS' if ok else 'FAIL'}  {name}: exit={code} script_errors={len(errors)} "
              f"failed_checks={len(fails)} ({time.time() - start:.0f}s)  {log}")
        for line in (errors + fails)[:8]:
            print("        " + line[:200])
        if not ok:
            failed.append(name)

    print(f"\n{len(names) - len(failed)}/{len(names)} checks clean" + (f"; failed: {','.join(failed)}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
