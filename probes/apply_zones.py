"""apply_zones: patch the group-A zones (same-speed reference match) into "gta 6 Day 1 fixed.mp4" without re-encoding the
rest: each zone window (padded, snapped to keyframes every 0.2 s) is rebuilt by zoneswap, then the file is re-assembled
with the concat demuxer (stream copy) and the original audio. Writes "gta 6 Day 1 fixed2.mp4".
Work files go on the SSD.
"""
import concurrent.futures as cf, json, subprocess, sys
from pathlib import Path

S = Path.home() / "Movies/VAXLO Streams"
P = S / "patch-source"
FIX = S / "gta 6 Day 1 fixed.mp4"
ORIG = S / "gta 6 Day 1.mp4"
OUT = S / "gta 6 Day 1 fixed2.mp4"
WORK = Path("/Volumes/Project Dev/VAXLO-work/zones"); WORK.mkdir(parents=True, exist_ok=True)
PY = str(Path.home() / "Developer/cliprift-studio/.venv/bin/python")
ZS = str(Path(__file__).with_name("zoneswap.py"))
REF = {"part1": P / "radbrad-gta6-part1.mp4", "part2": P / "radbrad-gta6-part2.mp4"}

kf = [float(x.split(",")[0]) for x in subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                                        "-of", "csv=p=0", str(FIX)], capture_output=True, text=True).stdout.split()
      if x.endswith(",K") or ",K_" in x or x.split(",")[-1].startswith("K")]
print(len(kf), "keyframes", flush=True)
snap_lo = lambda t: max(k for k in kf if k <= t)
snap_hi = lambda t: min((k for k in kf if k >= t), default=kf[-1])

zones = [z for z in json.load(open(P / "zones.json")) if z["group"] == "A"]
wins = []
for z in sorted(zones, key=lambda z: z["start"]):
    a, b = snap_lo(z["start"] - 2), snap_hi(z["end"] + 2)
    off = z["ref_t"][0] - (z["start"] - 0.25)
    if wins and a <= wins[-1]["b"] + 4 and wins[-1]["ref"] == z["ref"]:
        wins[-1]["b"] = max(wins[-1]["b"], b)
    else:
        wins.append({"a": a, "b": b, "ref": z["ref"], "off": off})
print(len(wins), "windows", flush=True)


def run(i_w):
    i, w = i_w
    out = WORK / f"w{i:03d}.mp4"
    r = subprocess.run([PY, ZS, str(FIX), str(REF[w["ref"]]), f"{w['a']:.6f}", f"{w['b'] - w['a']:.6f}", f"{w['off']:.3f}",
                        str(out), "--video-only", "--skip-empty"], capture_output=True, text=True)
    w["file"] = str(out) if r.returncode == 0 else None
    w["log"] = [l for l in r.stdout.splitlines() if l.startswith("done") or l.startswith("SKIP")][-1:] or [r.stderr[-200:]]
    return i, w


with cf.ThreadPoolExecutor(5) as ex:
    for i, w in ex.map(run, enumerate(wins)):
        print(f"window {i} {w['a']:.1f}-{w['b']:.1f}: {w['log'][0]}", flush=True)

used = [w for w in wins if w["file"]]
lines, t = [], 0.0
for w in used:
    lines += [f"file '{FIX}'", f"inpoint {t:.6f}", f"outpoint {w['a']:.6f}", f"file '{w['file']}'"]
    t = w["b"]
lines += [f"file '{FIX}'", f"inpoint {t:.6f}"]
lst = WORK / "splice.txt"; lst.write_text("\n".join(lines) + "\n")
subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", str(lst), "-i", str(ORIG), "-map", "0:v",
                "-map", "1:a", "-c", "copy", "-movflags", "+faststart", str(OUT)], check=True)
json.dump(used, open(WORK / "applied.json", "w"), indent=1)
d = lambda f, s: float(subprocess.run(["ffprobe", "-v", "error", "-select_streams", s, "-show_entries", "stream=duration",
                                       "-of", "csv=p=0", str(f)], capture_output=True, text=True).stdout.strip() or 0)
print(f"== done {OUT}: {len(used)} windows patched; video {d(OUT, 'v:0'):.3f}s audio {d(OUT, 'a:0'):.3f}s", flush=True)
