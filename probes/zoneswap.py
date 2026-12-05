"""zoneswap: fix ONLY the stretches of Parth's GTA 6 recording where frames dropped (OBS skipped frames).
For each bad zone: the last good frame before it and the first good frame after it are matched to a clean reference
capture (theRadBrad), and the reference's continuous footage between those two moments replaces the zone, timed to fit
the zone exactly. Everything that was already smooth stays Parth's original. Audio is always Parth's.

Usage: zoneswap.py OUR.mp4 REF.mp4 OUR_START DUR COARSE_OFFSET OUT.mp4
"""
import json, subprocess, sys
import numpy as np

OUR, REF, S0, DUR, OFF, OUT = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]), sys.argv[6]
W, H = 2560, 1440
FW, FH = 96, 54
CAM = (2124, 1107, 422, 316)
FPS = 60000 / 1001
DUP = 0.5            # fingerprint diff below this = same game frame
JOIN = 1.0           # hitches closer than this (s) belong to one bad zone
SEARCH = 8.0         # how far (s) around the coarse offset to look for the zone edges in the reference
MATCH = 0.90         # edge frames must match the reference at least this well
MARGIN = SEARCH + 2

m = np.ones((FH, FW), bool); m[CAM[1] * FH // H:, CAM[0] * FW // W:] = False


def stream(path, ss, dur, w, h, fmt="rgb24", ch=3):
    vf = "null" if (w, h) == (W, H) else f"scale={w}:{h}:flags=area"
    p = subprocess.Popen(["ffmpeg", "-v", "error", "-ss", f"{max(0, ss):.3f}", "-t", f"{dur:.3f}", "-i", path, "-an",
                          "-vf", vf, "-pix_fmt", fmt, "-f", "rawvideo", "-"], stdout=subprocess.PIPE)
    n = w * h * ch
    while (b := p.stdout.read(n)) and len(b) == n:
        yield np.frombuffer(b, np.uint8).reshape((h, w, ch) if ch > 1 else (h, w))
    p.stdout.close(); p.wait()


def normed(a):
    v = a[:, m].astype(np.float32); v -= v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6)


print("fingerprinting...", flush=True)
ofp = np.stack(list(stream(OUR, S0, DUR, FW, FH, "gray", 1))).astype(np.float32)
r0 = max(0.0, S0 + OFF - MARGIN)
rfp = np.stack(list(stream(REF, r0, DUR + 2 * MARGIN, FW, FH, "gray", 1))).astype(np.float32)
on, rn = normed(ofp), normed(rfp)

# 1. game-frame runs in our footage; a run held > 2 slots = a dropped-frame hitch
runs, st = [], 0
for i in range(1, len(ofp) + 1):
    if i == len(ofp) or np.abs(ofp[i] - ofp[i - 1]).mean() > DUP:
        runs.append((st, i - st)); st = i
hitch = [(a, n) for a, n in runs if n > 2]

# 2. bad zones: cluster hitches; zone = from the last good frame before the first hitch to the first good frame after the last
zones = []
for a, n in hitch:
    if zones and a - zones[-1]["b"] <= JOIN * FPS:
        zones[-1]["b"] = a + n; zones[-1]["hitches"] += 1
    else:
        zones.append({"a": a, "b": a + n, "hitches": 1})


def ref_at(k):  # best reference frame for our frame k, near the coarse offset
    t = S0 + k / FPS + OFF - r0
    lo, hi = max(0, int((t - SEARCH) * 60)), min(len(rn), int((t + SEARCH) * 60))
    c = rn[lo:hi] @ on[k]; j = int(c.argmax())
    return lo + j, float(c[j])


plan, report = {}, []
for z in zones:
    a, b = z["a"], min(z["b"], len(ofp) - 1)          # a = held (real) frame at zone start, b = first good frame after
    ra, ca = ref_at(a); rb, cb = ref_at(b)
    ratio = (rb - ra) / 60 / max((b - a) / FPS, 1e-3)
    ok = ca >= MATCH and cb >= MATCH and 0.9 <= ratio <= 1.1
    report.append({"our": f"{S0 + a / FPS:.2f}-{S0 + b / FPS:.2f}", "hitches": z["hitches"], "edge_match": [round(ca, 3), round(cb, 3)],
                   "ref": f"{r0 + ra / 60:.2f}-{r0 + rb / 60:.2f}", "speed": round(ratio, 2), "swapped": ok})
    if ok:
        for k in range(a + 1, b):                        # every frame inside the zone comes from the reference, in order
            plan[k] = ra + round((k - a) / (b - a) * (rb - ra))
print(json.dumps(report, indent=1), flush=True)
if not plan and "--skip-empty" in sys.argv:
    print("SKIP no zone swapped", flush=True); sys.exit(3)

need = set(plan.values())
ref_full = {}
for j, f in enumerate(stream(REF, r0, DUR + 2 * MARGIN, W, H)):
    if j in need:
        ref_full[j] = f.copy()
    if need and j >= max(need):
        break

# colour: per zone, map the reference's tones onto Parth's using the matched start frames
x, y, w, h = CAM
cm = np.ones((H, W), bool); cm[y:y + h, x:x + w] = False
enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", "60000/1001",
                        "-i", "-", "-ss", f"{S0:.3f}", "-t", f"{DUR:.3f}", "-i", OUR, "-map", "0:v"]
                       + ([] if "--video-only" in sys.argv else ["-map", "1:a:0", "-c:a", "aac", "-b:a", "192k", "-shortest"])
                       + ["-c:v", "hevc_videotoolbox", "-b:v", "40M", "-tag:v", "hvc1", "-pix_fmt", "yuv420p", OUT], stdin=subprocess.PIPE)
tone = None
for k, f in enumerate(stream(OUR, S0, DUR, W, H)):
    if k in plan and plan[k] in ref_full:
        r = ref_full[plan[k]].astype(np.float32)
        if tone is None:
            # Parth's camera box: keep it on top (from his own frame) unless it isn't there (camera off: the corner is game)
            ca_ = last[y:y + h, x:x + w].astype(np.float32).ravel(); cr_ = r[y:y + h, x:x + w].ravel()
            cam_on = np.corrcoef(ca_, cr_)[0, 1] < 0.6
            om, os_ = last[cm].reshape(-1, 3).mean(0), last[cm].reshape(-1, 3).std(0) + 1e-3
            rm, rs = r[cm].reshape(-1, 3).mean(0), r[cm].reshape(-1, 3).std(0) + 1e-3
            tone = (rm, rs, om, os_)
        rm, rs, om, os_ = tone
        out = np.clip((r - rm) / rs * os_ + om, 0, 255).astype(np.uint8)
        if cam_on:
            out[y:y + h, x:x + w] = f[y:y + h, x:x + w]
        enc.stdin.write(out.tobytes())
    else:
        tone, last = None, f
        enc.stdin.write(f.tobytes())
enc.stdin.close(); enc.wait()
print("done", OUT, f"zones swapped {sum(r['swapped'] for r in report)}/{len(report)}, frames from reference {len(plan)}", flush=True)
