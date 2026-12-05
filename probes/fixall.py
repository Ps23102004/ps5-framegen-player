"""fixall: run zoneswap over Parth's whole GTA 6 Day 1 recording in 60 s chunks (4 in parallel), then stitch the video
back together and mux ALL original audio tracks (mix, mic, game) untouched -> "gta 6 Day 1 fixed.mp4".
Per chunk, the reference (theRadBrad part 1 or 2) and the coarse offset come from 4 fps fingerprints.
Usage: fixall.py
"""
import concurrent.futures as cf, json, subprocess, sys, time
from pathlib import Path
import numpy as np

S = Path.home() / "Movies/VAXLO Streams"
P = S / "patch-source"
OUR = S / "gta 6 Day 1.mp4"
OUT = S / "gta 6 Day 1 fixed.mp4"
WORK = P / "chunks"
REFS = [P / "radbrad-gta6-part1.mp4", P / "radbrad-gta6-part2.mp4"]
PY = str(Path.home() / "Developer/cliprift-studio/.venv/bin/python")
ZS = str(Path(__file__).with_name("zoneswap.py"))
CHUNK, WORKERS = 60.0, 4
CAMX, CAMY = 38, 18                     # facecam corner in the 48x27 fingerprints (masked)
WORK.mkdir(exist_ok=True)


def fp(path, cache):
    if not cache.exists():
        subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-vf", "fps=4,scale=48:27,format=gray", "-f", "rawvideo",
                        str(cache)], check=True)
    a = np.fromfile(cache, np.uint8).reshape(-1, 27, 48).astype(np.float32)
    m = np.ones((27, 48), bool); m[CAMY:, CAMX:] = False
    v = a[:, m]; v -= v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6)


def dur(p):
    return float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(p)],
                                capture_output=True, text=True).stdout)


print("fingerprints...", flush=True)
our = fp(OUR, P / "our_fp_4fps.gray")
refs = [(r, fp(r, P / f"{r.stem}_fp_4fps.gray")) for r in REFS if r.exists()]
total = dur(OUR)

plan = []
for i in range(int(np.ceil(total / CHUNK))):
    s = i * CHUNK
    d = min(CHUNK, total - s)
    seg = our[int(s * 4):int((s + d) * 4)]
    best = None
    for ref, rf in refs:                             # per sample: best match anywhere in this reference
        c = seg @ rf.T
        j = c.argmax(1); v = c.max(1)
        good = v >= 0.85
        if good.sum() >= 8:
            offs = j[good] / 4 - (s + np.nonzero(good)[0] / 4)
            off = float(np.median(offs))
            n = int((np.abs(offs - off) < 8).sum())
            if not best or n > best[2]:
                best = (str(ref), off, n)
    plan.append({"i": i, "start": s, "dur": d, "ref": best[0] if best else None, "off": best[1] if best else None,
                 "votes": best[2] if best else 0})
json.dump(plan, open(WORK / "plan.json", "w"), indent=1)
print(f"{len(plan)} chunks, {sum(1 for p in plan if p['ref'])} with a reference match", flush=True)


def passthrough(p, out):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{p['start']:.3f}", "-t", f"{p['dur']:.3f}", "-i", str(OUR),
                    "-map", "0:v", "-vf", "format=rgb24,format=yuv420p", "-c:v", "hevc_videotoolbox", "-b:v", "40M",
                    "-tag:v", "hvc1", str(out)], check=True)


def run(p):
    out = WORK / f"c{p['i']:04d}.mp4"
    if out.exists() and dur(out) > p["dur"] - 0.1:
        return p["i"], "cached"
    if p["ref"]:
        r = subprocess.run([PY, ZS, str(OUR), p["ref"], f"{p['start']:.3f}", f"{p['dur']:.3f}", f"{p['off']:.3f}", str(out),
                            "--video-only", "--skip-empty"], capture_output=True, text=True)
        if r.returncode == 0:
            last = [l for l in r.stdout.splitlines() if l.startswith("done")]
            return p["i"], last[-1] if last else "done"
        if r.returncode != 3:
            print(f"chunk {p['i']} zoneswap failed: {r.stderr[-300:]}", flush=True)
    passthrough(p, out)
    return p["i"], "passthrough"


t0 = time.time()
with cf.ThreadPoolExecutor(WORKERS) as ex:
    for k, (i, msg) in enumerate(ex.map(run, plan), 1):
        print(f"[{k}/{len(plan)} {time.time() - t0:.0f}s] chunk {i}: {msg}", flush=True)

lst = WORK / "list.txt"
lst.write_text("".join(f"file '{WORK / f'c{p['i']:04d}.mp4'}'\n" for p in plan))
subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", str(lst), "-i", str(OUR),
                "-map", "0:v", "-map", "1:a", "-c", "copy", "-movflags", "+faststart", str(OUT)], check=True)
print(f"== done {OUT}: {dur(OUT):.1f}s (original {total:.1f}s)", flush=True)
