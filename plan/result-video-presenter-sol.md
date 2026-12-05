Implemented [Video.swift](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/Video.swift:183) with pooled NV12-to-BGRA conversion, area-downsampled luma MAD, and a drop counter.

Implemented [Presenter.swift](/Users/parthsingh/Developer/ps5-framegen/Player/Sources/Presenter.swift:33) with native fullscreen mode selection and restoration, one outstanding present, real-frame priority, a CoreText HUD, and simulated headless vsync.

The combined Swift typecheck passed, and both Metal shaders compiled offline with `-Werror`. The [scratch selftest driver](/Users/parthsingh/Developer/ps5-framegen/Player/scratch-sol/Selftests.swift) built and launched. Both tests reported `Metal unavailable`, so GPU color accuracy, presentation ordering, and physical display behavior remain unverified.

Integration still needs Pipeline to pass the **new** epoch to `invalidate` and supply HUD metrics through `setHUDText`. Live capture must deliver NV12. The frozen shared types cover these paths.