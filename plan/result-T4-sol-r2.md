Fixed all five major findings and the requested minors in [capture_probe.swift](/Users/parthsingh/Developer/ps5-framegen/research/probes/capture_probe.swift).

1. **Delivered format.** Compares width, height, and FourCC against the device’s pre-capture baseline, starting with the first delivered frame. Logs `videoOutput.videoSettings` after commit.
2. **Immediate stop.** The first active or delivered format change triggers a session stop as soon as AVFoundation allows it, skips all remaining cycles, and includes the change in `VIDEO VERDICT: FAIL`.
3. **Card rate.** Counts AVFoundation drop callbacks and PTS gaps over 1.5 median frame periods. Estimates card fps from inferred frame slots over the open-cycle PTS span.
4. **Cadence and phase.** Labels zero sparse-luma MAD as `bit_identical`, reports MAD p5/p50/p95, and logs grid phase for every timed frame. The phase report includes drift in ms/s and beat period. The CSV retains `host_s` and `luma_mad` and adds the aliases needed by `cadence_ref.py`.
5. **Display refresh.** Lists every active display’s nominal mode rate and identifies `present_probe` on the LG as the source of measured refresh.

Before cycle 1, the probe requests camera and microphone access for the enabled inputs and exits with a clear failure verdict if access is denied or restricted. The report footer prints the cadence command with the actual `--csv` path. For stdout saved as `capture.csv`, it prints:

```sh
python3 research/probes/cadence_ref.py run 'capture.csv'
```

**Build** succeeded with 0 errors and no compiler diagnostics. The sandbox required a temporary Swift module cache.

```text
swiftc exit 0
```

**Single no-device run**

```text
Elgato 4K S not found
probe exit 0
```

**Forbidden-call grep** produced no output and exited 1, meaning no matches.

```sh
grep -n "lockForConfiguration\|activeFormat *=\|FrameDuration *=\|sessionPreset" capture_probe.swift
```

The cadence reference passed all six self-tests and read a synthetic CSV with the probe’s schema.

**Not done**

- No Elgato capture run. Format-change shutdown, permission prompts and denial, and live capture measurements remain unverified.
- No measured LG refresh, OBS drop counts, or helper underrun counts.