Implemented [capture_probe.swift](/Users/parthsingh/Developer/ps5-framegen/research/probes/capture_probe.swift).

**Build**

```sh
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 research/probes/capture_probe.swift -o research/probes/capture_probe
```

Exit 0 with empty output. The build used a temporary module cache under `research/probes/`, which was removed afterward.

**No-device run**

```text
$ ./research/probes/capture_probe
Elgato 4K S not found
```

Ran once. Exit 0.

**Forbidden-call check** from `research/probes/`

```sh
grep -n "lockForConfiguration\|activeFormat *=\|FrameDuration *=\|sessionPreset" capture_probe.swift
```

Empty output. Exit 1 means no matches.

The probe includes the five-second closed gaps in `--seconds` and reports a separate open-cycle rate. It classifies a frame as a duplicate when the sampled luma difference is zero.

**Not done**

- Hardware capture cycles, measurements, and video or audio verdicts.
- OBS dropped-frame and BlackHole helper underrun checks.