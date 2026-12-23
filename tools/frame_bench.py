"""Time the same scripted fight on one or more checkouts and print a comparison.

    python tools/frame_bench.py --godot <godot_console.exe> --out <data dir> \
        --project <old checkout> --project <new checkout> [--runs 3] [--window]

Runs are interleaved (old, new, old, new...) so background load hits both alike, and the
best run of each case is reported: noise only ever adds time. Numbers are for the machine
this ran on. They are not Quest frame times.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent


def run(godot, project, out, window):
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    # an older checkout may not have the bench yet; it only needs these two files
    for name in ("frame_bench.gd", "frame_bench.tscn"):
        target = project / "tools" / name
        if target.resolve() != (HERE / name).resolve():
            shutil.copyfile(HERE / name, target)
    env = dict(os.environ, APPDATA=str(out), XDG_DATA_HOME=str(out),
               TCVR_RELAY_URL="ws://127.0.0.1:9/ws", TCVR_LOG_URL="http://127.0.0.1:9/logs")
    cmd = [godot, "--xr-mode", "off", "--path", str(project), "--fixed-fps", "72"]
    cmd += ["--disable-vsync", "--resolution", "1680x1760"] if window else ["--headless"]
    with (out / "bench.log").open("w", encoding="utf-8") as fh:
        subprocess.run(cmd + ["tools/frame_bench.tscn"], stdout=fh, stderr=subprocess.STDOUT, env=env,
                       timeout=900, check=True)
    return json.loads(next(out.rglob("frame_bench.json")).read_text())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--godot", default=os.environ.get("GODOT", "godot"))
    ap.add_argument("--out", required=True)
    ap.add_argument("--project", action="append", help="Checkout to time (repeat to compare); default: this one")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--window", action="store_true", help="Draw too: adds draw calls, primitives, render CPU/GPU ms")
    args = ap.parse_args()
    projects = [Path(p).resolve() for p in (args.project or [HERE.parent])]
    out = Path(args.out).resolve()
    runs = {p: [] for p in projects}
    for i in range(args.runs):
        for n, p in enumerate(projects):
            runs[p].append(run(args.godot, p, out / f"p{n}-run{i}", args.window))
    print(f"machine: {platform.node()} / {platform.processor()} (PC numbers, not Quest)")
    keys = ["avg_ms", "p95_ms", "p99_ms", "max_ms"] + (["draws", "prims", "render_cpu", "gpu"] if args.window else [])
    summary = {}
    for case in range(len(runs[projects[0]][0])):
        for n, p in enumerate(projects):
            rows = [r[case] for r in runs[p]]
            best = {k: min(r[k] for r in rows) for k in keys}
            name = f"{rows[0]['vehicle']}/{rows[0]['level']}"
            summary.setdefault(name, {})[str(p)] = best
            print(f"{name:14} [{n}] " + "  ".join(f"{k}={best[k]:.2f}" for k in keys))
    (out / "summary.json").write_text(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
