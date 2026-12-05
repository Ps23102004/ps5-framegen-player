"""sectionswap: where Parth's GTA 6 recording stutters (OBS skipped frames) and a clean reference capture shows the same
scene, replace the WHOLE section's picture with the reference footage (continuous, no frame mixing). Parth's audio
(voice + game) stays untouched; his facecam is dropped inside swapped sections.

Usage: sectionswap.py OUR.mp4 REF.mp4 OUR_START DUR COARSE_OFFSET OUT.mp4
  COARSE_OFFSET: ref_time ~= our_time + COARSE_OFFSET (from a fingerprint search)
"""
import json, subprocess, sys
import numpy as np

OUR, REF, S0, DUR, OFF, OUT = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]), sys.argv[6]
W, H = 2560, 1440
CAM = (2124, 1107, 422, 316)
SEARCH = 6.0          # local search window for the offset (s)
MIN_CORR = 0.85       # 4 fps fingerprint match needed for a swap
MIN_LEN = 2.0         # shortest section worth swapping (s)
STEP = 0.25


def fps_gray(path, ss, dur, fps, w, h):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{max(0, ss):.3f}", "-t", f"{dur:.3f}", "-i", path, "-an",
                          "-vf", f"fps={fps},scale={w}:{h}:flags=area,format=gray", "-f", "rawvideo", "-"],
                         capture_output=True, check=True).stdout
    return np.frombuffer(raw, np.uint8).reshape(-1, h, w).astype(np.float32)


def normed(a, w, h):
    m = np.ones((h, w), bool); m[CAM[1] * h // H:, CAM[0] * w // W:] = False
    v = a[:, m]; v = v - v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6)


# 1. coarse: 4 fps, best local offset per our sample
r0 = S0 + OFF - SEARCH - 1
o4 = normed(fps_gray(OUR, S0, DUR, 4, 48, 27), 48, 27)
r4 = normed(fps_gray(REF, r0, DUR + 2 * SEARCH + 2, 4, 48, 27), 48, 27)
samples = []
for k in range(len(o4)):
    t = S0 + k * STEP
    c0 = int(round((t + OFF - r0) / STEP))
    lo, hi = max(0, c0 - int(SEARCH / STEP)), min(len(r4), c0 + int(SEARCH / STEP) + 1)
    c = r4[lo:hi] @ o4[k]; j = int(c.argmax())
    samples.append((t, r0 + (lo + j) * STEP - t, float(c[j])))

# 2. sections: consecutive good matches with a steady offset
secs, cur = [], None
for t, off, c in samples:
    if c >= MIN_CORR and cur and abs(off - cur["off"]) <= 0.3:
        cur["end"] = t + STEP; cur["offs"].append(off)
    else:
        if cur and cur["end"] - cur["start"] >= MIN_LEN:
            secs.append(cur)
        cur = {"start": t, "end": t + STEP, "off": off, "offs": [off]} if c >= MIN_CORR else None
if cur and cur["end"] - cur["start"] >= MIN_LEN:
    secs.append(cur)

# 2b. merge neighbours on the same timeline (same offset) across short dips, so the swap is one continuous piece
merged = []
for s_ in secs:
    if merged and abs(np.median(s_["offs"]) - np.median(merged[-1]["offs"])) <= 0.15 and s_["start"] - merged[-1]["end"] <= 4.0:
        merged[-1]["end"] = s_["end"]; merged[-1]["offs"] += s_["offs"]
    else:
        merged.append(s_)
secs = merged

# 3. refine each section's offset to the frame (60 fps fingerprints over the section's middle second)
for s in secs:
    mid = (s["start"] + s["end"]) / 2
    off = float(np.median(s["offs"]))
    o = normed(fps_gray(OUR, mid - 0.5, 1.0, 60, 96, 54), 96, 54)
    r = normed(fps_gray(REF, mid - 0.5 + off - 0.5, 2.0, 60, 96, 54), 96, 54)
    n = len(o); scores = [float((r[j:j + n] * o).sum(1).mean()) for j in range(len(r) - n)]
    j = int(np.argmax(scores))
    s["off"] = round(off - 0.5 + j / 60, 4); s["fine_corr"] = round(scores[j], 3)
    s.pop("offs")
print(json.dumps(secs, indent=1), flush=True)

# 4. render: our picture outside sections, reference picture inside, our audio throughout
pieces, t = [], S0
for s in secs:
    if s["start"] > t:
        pieces.append(("our", t, s["start"]))
    pieces.append(("ref", s["start"], s["end"], s["off"]))
    t = s["end"]
if t < S0 + DUR:
    pieces.append(("our", t, S0 + DUR))

args = ["ffmpeg", "-v", "error", "-y", "-ss", f"{S0:.3f}", "-t", f"{DUR:.3f}", "-i", OUR,
        "-ss", f"{max(0, r0):.3f}", "-t", f"{DUR + 2 * SEARCH + 2:.3f}", "-i", REF]
fc, labels = [], []
for i, p in enumerate(pieces):
    if p[0] == "our":
        a, b = p[1] - S0, p[2] - S0
        fc.append(f"[0:v]trim=start={a:.4f}:end={b:.4f},setpts=PTS-STARTPTS,fps=60000/1001,format=yuv420p[v{i}]")
    else:
        a, b = p[1] + p[3] - r0, p[2] + p[3] - r0
        fc.append(f"[1:v]trim=start={a:.4f}:end={b:.4f},setpts=PTS-STARTPTS,scale={W}:{H},fps=60000/1001,format=yuv420p[v{i}]")
    labels.append(f"[v{i}]")
fc.append("".join(labels) + f"concat=n={len(pieces)}:v=1:a=0[v]")
args += ["-filter_complex", ";".join(fc), "-map", "[v]", "-map", "0:a:0", "-c:v", "hevc_videotoolbox", "-b:v", "40M",
         "-tag:v", "hvc1", "-c:a", "aac", "-b:a", "192k", "-shortest", OUT]
subprocess.run(args, check=True)
swapped = sum(s["end"] - s["start"] for s in secs)
print(f"done {OUT}: {len(secs)} sections swapped, {swapped:.1f} of {DUR:.0f} s", flush=True)
