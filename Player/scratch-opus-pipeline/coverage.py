import csv, sys
for path in sys.argv[1:]:
    rows = list(csv.DictReader(l for l in open(path) if not l.startswith('#')))
    dist = [r for r in rows if r['kind'] == 'real' and r['distinct'] == '1']
    locked = [r for r in dist if r['locked'] == '1']
    pred = [r for r in rows if r['kind'] == 'predicted']
    shown = [r for r in pred if r['presented'] and r['miss_reason'] == '']
    miss = {}
    for r in pred:
        if r['miss_reason']: miss[r['miss_reason']] = miss.get(r['miss_reason'], 0) + 1
    sup = sum(1 for r in rows if r['miss_reason'].startswith('suppress'))
    held = sum(1 for r in rows if r['miss_reason'] == 'held')
    print(f"{path}: distinct {len(dist)} locked distinct {len(locked)} slots {len(pred)} shown {len(shown)} "
          f"coverage shown/locked {100*len(shown)/max(1,len(locked)):.1f}% shown/distinct {100*len(shown)/max(1,len(dist)):.1f}% "
          f"suppressions {sup} held dups {held} misses {miss}")
