"""diagnose: every remaining frame-drop zone in the fixed GTA 6 recording, sorted by what can fix it.
Zones come from the freeze scan of the fixed file; each zone's edges are matched (4 fps fingerprints, whole reference)
against theRadBrad part 1 + part 2.
  A same-speed match exists (should swap with a wider search)     B match but timing differs (needs speed change)
  C no match in the references (Parth played it differently / not covered)
Usage: diagnose.py  -> prints summary, writes patch-source/zones.json
"""
import json
from pathlib import Path
import numpy as np

P = Path.home() / "Movies/VAXLO Streams/patch-source"
freeze = [float(l) for l in open(P / "fixed-stutter-map.txt") if l.strip() and l.strip() != "done"]
CAMX, CAMY = 38, 18


def load(f):
    a = np.fromfile(f, np.uint8).reshape(-1, 27, 48).astype(np.float32)
    m = np.ones((27, 48), bool); m[CAMY:, CAMX:] = False
    v = a[:, m]; v -= v.mean(1, keepdims=True)
    return v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-6)


our = load(P / "our_fp_4fps.gray")
refs = {n: load(P / f"radbrad-gta6-{n}_fp_4fps.gray") for n in ("part1", "part2") if (P / f"radbrad-gta6-{n}_fp_4fps.gray").exists()}

zones = []
for t in sorted(freeze):
    if zones and t - zones[-1]["end"] <= 1.0:
        zones[-1]["end"] = t + 0.1; zones[-1]["hitches"] += 1
    else:
        zones.append({"start": t, "end": t + 0.1, "hitches": 1})
zones = [z for z in zones if z["hitches"] >= 2]          # single blips: not visible as a stutter


def best(k):
    out = []
    for n, r in refs.items():
        c = r @ our[min(k, len(our) - 1)]; j = int(c.argmax()); out.append((float(c[j]), n, j / 4))
    return max(out)


for z in zones:
    a, b = int((z["start"] - 0.25) * 4), int((z["end"] + 0.25) * 4) + 1
    ca, na, ta = best(a); cb, nb, tb = best(b)
    span = (b - a) / 4
    z.update(edge=[round(ca, 2), round(cb, 2)], ref=na if na == nb else f"{na}/{nb}", ref_t=[round(ta, 2), round(tb, 2)])
    speed = (tb - ta) / span if na == nb and tb > ta else None
    z["speed"] = round(speed, 2) if speed else None
    if min(ca, cb) >= 0.85 and speed and 0.9 <= speed <= 1.1:
        z["group"] = "A"
    elif min(ca, cb) >= 0.85 and speed and 0.5 <= speed <= 2.0:
        z["group"] = "B"
    else:
        z["group"] = "C"
json.dump(zones, open(P / "zones.json", "w"), indent=1)
for g in "ABC":
    zz = [z for z in zones if z["group"] == g]
    print(f"group {g}: {len(zz)} zones, {sum(z['hitches'] for z in zz)} hitches, {sum(z['end'] - z['start'] for z in zz) / 60:.1f} min")
for z in zones:
    if z["hitches"] >= 15:
        m = int(z["start"]); print(f"  {m // 3600}:{m % 3600 // 60:02d}:{m % 60:02d} {z['hitches']:3d} hitches {z['end'] - z['start']:5.1f}s group {z['group']} edge {z['edge']} speed {z['speed']}")
