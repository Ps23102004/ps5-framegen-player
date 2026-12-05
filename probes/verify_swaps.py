"""verify_swaps: find spots where the fixed recording's picture no longer matches Parth's original scene (a wrong
reference insert, e.g. a black/loading screen matched to the wrong place) and put his original frames back there.
Compares 4 fps fingerprints of the original vs "fixed" (facecam corner masked). A correct swap is the same scene
rendered by another player (high match); a wrong one is a different scene (low match).
Splices the reverts into IN (stream copy around them) -> OUT.  Usage: verify_swaps.py IN OUT
"""
import json, os, subprocess, sys
from pathlib import Path
import numpy as np

S = Path.home() / "Movies/VAXLO Streams"
P = S / "patch-source"
W = Path("/Volumes/Project Dev/VAXLO-work"); R = W / "reverts"; R.mkdir(parents=True, exist_ok=True)
ORIG = Path(os.environ.get("ORIG", S / "gta 6 Day 1.mp4"))
IN, OUT = Path(sys.argv[1]), Path(sys.argv[2])
LOW = 0.6


def load(f):
    a = np.fromfile(f, np.uint8).reshape(-1, 27, 48).astype(np.float32)
    m = np.ones((27, 48), bool); m[18:, 38:] = False
    v = a[:, m]; v -= v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6), a[:, m].std(1)


o, ostd = load(W / "our_fp_4fps.gray")
f, fstd = load(W / "fixed_fp_4fps.gray")
n = min(len(o), len(f))
corr = (o[:n] * f[:n]).sum(1)
flat = (ostd[:n] < 4) & (fstd[:n] < 4)              # both near-uniform (black/fade): correlation is meaningless there
bad = (corr < LOW) & ~flat
runs, i = [], 0
while i < n:
    if bad[i]:
        j = i
        while j < n and bad[j]:
            j += 1
        if j - i >= 2:
            runs.append([i / 4, j / 4])
        i = j
    else:
        i += 1
print(f"{len(runs)} spots where the fixed picture is a different scene than the original "
      f"({sum(b - a for a, b in runs):.1f} s)", flush=True)
for a, b in runs:
    print(f"  {int(a) // 60}:{int(a) % 60:02d}  {b - a:.2f}s  min match {corr[int(a * 4):int(b * 4)].min():.2f}", flush=True)
json.dump(runs, open(W / "wrong_swaps.json", "w"), indent=1)
if not runs:
    IN.replace(OUT) if IN != OUT else None
    print("== done: nothing to revert", flush=True); sys.exit(0)

kf = [float(x.split(",")[0]) for x in subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                                        "-of", "csv=p=0", str(IN)], capture_output=True, text=True).stdout.split()
      if x.endswith(",K") or ",K_" in x or x.split(",")[-1].startswith("K")]
lo = lambda t: max(k for k in kf if k <= t)
hi = lambda t: min((k for k in kf if k >= t), default=kf[-1])
wins = []
for a, b in runs:
    a, b = lo(a - 1), hi(b + 1)
    if wins and a <= wins[-1][1]:
        wins[-1][1] = max(wins[-1][1], b)
    else:
        wins.append([a, b])
lines, t = [], 0.0
for k, (a, b) in enumerate(wins):
    clip = R / f"r{k:03d}.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{a:.6f}", "-t", f"{b - a:.6f}", "-i", str(ORIG), "-map", "0:v",
                    "-vf", "format=rgb24,format=yuv420p", "-r", "60000/1001", "-c:v", "hevc_videotoolbox", "-b:v", "40M",
                    "-tag:v", "hvc1", str(clip)], check=True)
    lines += [f"file '{IN}'", f"inpoint {t:.6f}", f"outpoint {a:.6f}", f"file '{clip}'"]
    t = b
lines += [f"file '{IN}'", f"inpoint {t:.6f}"]
(R / "splice.txt").write_text("\n".join(lines) + "\n")
subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", str(R / "splice.txt"), "-i", str(ORIG),
                "-map", "0:v", "-map", "1:a", "-c", "copy", "-movflags", "+faststart", str(OUT)], check=True)
print(f"== done {OUT}: reverted {len(wins)} spots", flush=True)
