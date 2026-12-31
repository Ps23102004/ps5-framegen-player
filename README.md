# PS5 Framegen Player

A fullscreen macOS player for a PS5 captured through an Elgato 4K S. It displays each real frame as soon as it arrives, synthesizes intermediate predicted frames on the GPU (2x by default via 640x360 block matching), plays capture audio directly, and publishes real frames to OBS over Syphon (`PS5 Capture`), targeting ~33 ms capture-to-display latency.

## Build (macOS)

Run from the repository root:

```bash
Player/build.sh
```

This produces `Player/build/PS5Player.app` (optimized, Syphon embedded, ad-hoc signed).

## Run

Live capture (disable HDCP on the PS5 under **Settings > System > HDMI > Enable HDCP**):

```bash
Player/build/PS5Player.app/Contents/MacOS/PS5Player --screen LG --hz 240
```

File replay (no capture card required):

```bash
Player/build/PS5Player.app/Contents/MacOS/PS5Player --source file --clip testclips/colourA_4k60.mov --pace 60 --loop
```

## Tests

```bash
P=Player/build/PS5Player.app/Contents/MacOS/PS5Player
$P --test unit
$P --test colourcheck
$P --test quality
$P --test replay --pace 60 --seconds 20
```

## Repository Structure

- **`Player/`** — Swift/Metal application source, build/check scripts, and full CLI/keybinding documentation (see [`Player/README.md`](Player/README.md)).
- **`base/`** — Upstream Smooth60 reference and audio helpers.
- **`plan/`** — Architecture specs, latency analysis, review logs, and design notes.
- **`probes/`** — Python diagnostic and calibration scripts.
