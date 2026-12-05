"""refpatch: fill OBS skipped-frame hitches in Parth's GTA 6 recording with the matching REAL frames from a clean
reference capture of the same scene (theRadBrad walkthrough). Only where both edges of a hitch match the reference
near-perfectly (cutscenes); everything else stays untouched. Parth's facecam box is kept from his own frames.

Usage: refpatch.py OUR.mp4 REF.mp4 OUR_START OUR_DUR REF_OFFSET OUT.mov
  REF_OFFSET: ref_time = our_time + REF_OFFSET (coarse, from fingerprint search; refined per hitch)
"""
import json, subprocess, sys
import numpy as np

OUR, REF, S0, DUR, OFF, OUT = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]), sys.argv[6]
W, H = 2560, 1440
FW, FH = 64, 36                       # fingerprint size
CAM = (2124, 1107, 422, 316)           # x, y, w, h of Parth's facecam box in the 2560x1440 recording
OUR_FPS = 60000 / 1001
REF_FPS = 60.0
MARGIN = 4.0                           # seconds of extra reference around the segment
DUP = 0.5                              # mean abs fingerprint diff below this = same game frame
MATCH = 0.90                           # min normalized correlation for a hitch edge to count as matched

cmask = np.ones((FH, FW), bool)
cx0, cy0 = CAM[0] * FW // W, CAM[1] * FH // H
cmask[cy0:, cx0:] = False              # ignore the facecam corner when matching


def frames(path, ss, dur, w, h, fmt="rgb24", ch=3):
    cmd = ["ffmpeg", "-v", "error", "-ss", f"{ss:.3f}", "-t", f"{dur:.3f}", "-i", path, "-an",
           "-vf", f"scale={w}:{h}:flags=area" if (w, h) != (W, H) else "null", "-pix_fmt", fmt, "-f", "rawvideo", "-"]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    size = w * h * ch
    while True:
        b = p.stdout.read(size)
        if len(b) < size:
            break
        yield np.frombuffer(b, np.uint8).reshape(h, w, ch) if ch > 1 else np.frombuffer(b, np.uint8).reshape(h, w)
    p.wait()


def fp_all(path, ss, dur):
    return np.stack(list(frames(path, ss, dur, FW, FH, "gray", 1))).astype(np.float32)


def normed(a):
    v = a[..., cmask].reshape(len(a), -1)
    v = v - v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6)


print("fingerprinting...", flush=True)
ofp = fp_all(OUR, S0, DUR)
r0 = max(0.0, S0 + OFF - MARGIN)
rfp = fp_all(REF, r0, DUR + 2 * MARGIN)
on, rn = normed(ofp), normed(rfp)

# runs of identical game frames in our footage
runs, start = [], 0
for i in range(1, len(ofp) + 1):
    if i == len(ofp) or np.abs(ofp[i] - ofp[i - 1]).mean() > DUP:
        runs.append((start, i - start)); start = i


def ref_match(k):
    t = k / OUR_FPS + S0 + OFF - r0               # expected ref time (s, relative to r0)
    lo, hi = max(0, int((t - 3.5) * REF_FPS)), min(len(rn), int((t + 3.5) * REF_FPS))
    c = rn[lo:hi] @ on[k]
    j = int(c.argmax())
    return lo + j, float(c[j])


edges = []
plan = {}                                          # our slot index -> ref frame index
stats = {"hitches": 0, "patched": 0, "no_match": 0, "frames_replaced": 0}
for (a, n), nxt in zip(runs, runs[1:]):
    if n <= 2:
        continue
    stats["hitches"] += 1
    b = nxt[0]
    ra, ca = ref_match(a)
    rb, cb = ref_match(b)
    edges.append((round(ca, 3), round(cb, 3), rb - ra, n))
    if ca < MATCH or cb < MATCH or not (rb > ra) or (rb - ra) > 4 * n:
        stats["no_match"] += 1
        continue
    stats["patched"] += 1
    for i in range(2, n):                          # slots 0,1 are the real frame; later slots get the real next frames
        plan[a + i] = ra + round(i * (rb - ra) / n)
        stats["frames_replaced"] += 1
print(json.dumps(stats), flush=True)
import collections
print("edge corr min per hitch, deciles:", np.percentile([min(e[0], e[1]) for e in edges], [10, 30, 50, 70, 90]).round(3), flush=True)
print("bad order/len:", sum(1 for e in edges if not (0 < e[2] <= 4 * e[3])), flush=True)

need = sorted(set(plan.values()))
print(f"pulling {len(need)} reference frames...", flush=True)
ref_full, want = {}, set(need)
for j, f in enumerate(frames(REF, r0, DUR + 2 * MARGIN, W, H)):
    if j in want:
        ref_full[j] = f.copy()
    if j > need[-1] if need else True:
        break

# colour match: per channel mean/std of reference -> ours, measured on the matched pairs (outside the cam box)
print("writing...", flush=True)
x, y, w, h = CAM
enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}",
                        "-r", "60000/1001", "-i", "-", "-c:v", "hevc_videotoolbox", "-b:v", "40M", "-tag:v", "hvc1",
                        "-pix_fmt", "yuv420p", OUT], stdin=subprocess.PIPE)
gain = None
prev_real = None
for k, f in enumerate(frames(OUR, S0, DUR, W, H)):
    if k in plan and plan[k] in ref_full:
        r = ref_full[plan[k]].astype(np.float32)
        base = prev_real if prev_real is not None else f
        m = np.ones((H, W), bool); m[y:y + h, x:x + w] = False
        om, os_ = base[m].reshape(-1, 3).mean(0), base[m].reshape(-1, 3).std(0) + 1e-3
        rm, rs = r[m].reshape(-1, 3).mean(0), r[m].reshape(-1, 3).std(0) + 1e-3
        out = np.clip((r - rm) / rs * os_ + om, 0, 255).astype(np.uint8)
        out[y:y + h, x:x + w] = f[y:y + h, x:x + w]   # Parth's own camera stays
        enc.stdin.write(out.tobytes())
    else:
        prev_real = f
        enc.stdin.write(f.tobytes())
enc.stdin.close(); enc.wait()
print("done", OUT, flush=True)
