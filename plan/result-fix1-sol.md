Implemented `T-fix1-sol.md` in `Presenter.swift` and `Video.swift`.

- [`Presenter.pump`, `takeCandidate`, and `commit`](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/Presenter.swift:279) preserve the newest real picture across drawable timeouts and retry after 1, 2, 4, then up to 8 ms. They count and release expired predictions after acquisition or at the final commit check. Shutdown stops retries.
- [`Presenter.commitInfo`](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/Presenter.swift:92) exposes the commit timestamp and drawable wait from a preallocated, thread-safe 64-entry ring.
- [`Video.prepare` and `encode`](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/Video.swift:256) count unsupported FourCCs separately and log the first occurrence. A size or FourCC change rebuilds the texture pool and resets luma history so the first frame reports MAD 255.

`Player/check.sh Sources/Video.swift Sources/Presenter.swift` passed. The extended Metal selftests remain for the lead’s GPU run.