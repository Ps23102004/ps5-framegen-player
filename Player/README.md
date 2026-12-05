# PS5 Player

A fullscreen macOS player for a PS5 captured through an Elgato 4K S. It shows each real game frame as soon as it arrives, inserts predicted frames between them (2x by default, block matching at 640x360 on the GPU), plays the card's audio directly, and publishes the real frames to OBS as a Syphon server called "PS5 Capture". Target: about 33 ms from capture callback to visible response.

## Build

    Player/build.sh

Produces `Player/build/PS5Player.app` (optimized, Syphon embedded, ad-hoc signed). Run it from the repo root. Camera and microphone permission is asked on the first live run.

## Run live

    Player/build/PS5Player.app/Contents/MacOS/PS5Player --screen LG --hz 240

Useful flags (all are in `--help`):

- `--format best|2160p60|2160p30|1440p60|1080p60` (default best: uncompressed 2160p60, then 2160p30, then 1440p60). `--allow-compressed` accepts compressed card formats. `--device NAME` picks the capture device.
- `--gen 1|2|4` generated-frame factor (1 = real frames only). `--motion block|vtof`, `--strength X`, `--search-px N`, `--verify on|off`, `--deadline-ms N`.
- `--screen builtin|NAME`, `--hz N`, `--sync on|off`, `--drawables 2|3`, `--colorspace none|srgb|709`, `--hud on|off`.
- `--audio on|off`, `--audio-out NAME`, `--audio-buffer FRAMES`, `--audio-trim-ms MS`, `--blackhole on|off`.
- `--syphon on|off`, `--syphon-generated on|off` (also publish predicted frames), `--syphon-name NAME`.
- `--seconds N` stops after N seconds. `--out DIR` sets the output folder.

If the card shows no frames, turn off HDCP on the PS5 (Settings > System > HDMI > Enable HDCP).

## Run from a file (no card)

    Player/build/PS5Player.app/Contents/MacOS/PS5Player --source file --clip testclips/colourA_4k60.mov --pace 60 --loop

`--pace 60|30|native` sets the emit rate (use 60 for the `_4k60` clips, 30 for the `_4k30` clips). `--headless` runs without a window. The test clips are listed in `testclips/README.md`.

## Keys

G toggle generation, 1 / 2 / 4 set the factor, [ and ] change warp strength, H toggle the stats overlay, S toggle display sync, R real frames only, A / Z audio later / earlier by 1 ms (with Shift, 10 ms), Esc quit. Ctrl-C also exits cleanly.

## Tests

Run from the repo root so the default clip `testclips/colourA_4k60.mov` is found. Each test prints PASS/FAIL lines and ends with `RESULT: PASS|FAIL`; a failure exits with status 1.

    P=Player/build/PS5Player.app/Contents/MacOS/PS5Player
    $P --test unit                                   # selftests of every component
    $P --test colourcheck                            # decoded colour against reference
    $P --test quality                                # full-step score on consecutive distinct frames
    $P --test quality --truth testclips/truth60_gta5pc_4k60.mov    # half-step score against a true 60 fps clip
    $P --test replay --pace 60 --seconds 20          # gen 2 vs gen 1 through the whole pipeline, headless
    $P --test replay --pace 30 --clip testclips/colourA_4k30.mov --gpu-load on
    $P --test soak  --seconds 600           # long run, samples memory use

`--test` accepts `noop`, `unit`, `quality`, `replay`, `soak`, `colourcheck` (the `--help` text lists only the first four).

## Outputs

All under `Player/out/` (or `--out DIR`):

- `trace-<time>.csv` for every live or file run: one row per frame with arrival, due, ready, presented times and miss reasons.
- `quality/<clip>/`: `report.txt`, `pairs.csv`, labeled PNG crops (typical and worst), side-by-side videos.
- `replay/gen1`, `replay/gen2`: trace and summary of each run. `soak/`: trace and memory samples. `colourcheck/`: colour results.

## Known limits

- No test with the real Elgato yet. `LiveSource` start-up (format lock, permission, HDCP message) has only been type-checked and exercised up to device discovery.
- Headless latency numbers are simulated: arrivals come from the file with no USB delay, and "presented" times come from a simulated display grid, not the screen.
- Predicted frames can show ripple on flat regions; a fix is in progress.
- AirPods lag cannot be fixed by delaying the audio: Bluetooth adds its own delay after the player. Use the LG speakers or a wired output for calibration.
- Only 8-bit SDR BT.709 from the card is supported. HDR and 10-bit formats are rejected with a message.
