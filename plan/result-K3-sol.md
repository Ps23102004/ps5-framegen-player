Implemented [syphon_spike.swift](/Users/parthsingh/Developer/ps5-framegen/research/probes/syphon_spike.swift). Among eligible native 8-bit formats, it selects the highest frame rate and uses the requested FourCC order to break ties. The CSV retains the latest 262,144 events, while delivered FPS and drop counts cover the full run.

**Build** — `swiftc` exited 0 with no diagnostic output. **0 errors, 0 warnings.** The Metal shader compiled offline, and a synthetic frame log verified CSV output and summary calculations.

**Linkage**

```text
research/probes/syphon_spike:
    @rpath/Syphon.framework/Versions/A/Syphon (compatibility version 1.0.0, current version 1.0.0)
```

`LC_RPATH` is `@executable_path/../../vendor/Frameworks`.

**No-device run** — exit 0

```text
Syphon framework: /Users/parthsingh/Developer/ps5-framegen/vendor/Frameworks/Syphon.framework
Elgato 4K S not found
```

**Not done**

- Live Elgato capture, format negotiation, and shutdown via SIGINT or `--seconds` during capture.
- Runtime GPU conversion and Syphon client playback. The verification process had no Metal device.
- Compressed native samples without a pixel buffer are recorded as unpublished. The probe does not decode them.