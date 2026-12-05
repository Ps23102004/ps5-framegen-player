Implemented adaptive jitter buffering for the main output and BlackHole tee. Each uses the device buffer duration plus a 4–30 ms margin. The margin tracks a three-second peak of chunk lateness, decays at 1 ms per second, and boosts the affected output’s peak by 50% on each underrun. Status reports both active margins, and `jitterMarginMs` exposes the main margin. [AudioOut.swift](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/AudioOut.swift:78)

- `Player/check.sh Sources/AudioOut.swift` passed against the frozen stubs. No shared contract changes are needed.
- `AudioOut.selftest()` passed. The 20-second simulated replay with bursts up to 12 ms measured zero underruns or silent callbacks on either output after the first second. [Self-test](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/AudioOut.swift:1121)

Live BlackHole replay remains unverified.

