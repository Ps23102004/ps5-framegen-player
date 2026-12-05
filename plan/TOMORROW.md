# Hardware session runbook: 2026-11-29 (daytime)

> Evening update: steps 0-5 were run live with the owner. Current way to run (separate AirPods helper, `--hdr pq --hdr-display on --interp on`, `--record`), latency and known limits: plan/STATUS.md. The defaults below changed: `--hdr-white` default is 100 (not 203), the interpolation budget is 15 ms (`--deadline-ms`), and camera whips skip the in-between (`PS5_WHIP`, default 10).

About 2.5 hours. Do the steps in order. Never go live in OBS during any of this.
Write results in `results.txt`, a line per step. Commands run in Terminal.
"(not available)" = the app has no such switch yet.

## 0. Setup (20 min)

1. PS5 HDMI out -> Elgato **HDMI in**.
2. Elgato **HDMI out** -> LG **input 1** (passthrough).
3. Mac -> LG **input 2**.
4. Elgato USB-C -> a USB-C port **on the Mac itself**, no hub, with the Elgato's own cable.
5. PS5: Settings > System > HDMI > **Enable HDCP = off**.
6. PS5 HDR: leave **on**. The app now takes HDR from the card and converts it to normal (SDR) colours itself, for the LG window and for OBS. Step 2 compares HDR off once.
7. Mac: System Settings > Displays > LG > choose **1920x1080 (HiDPI)** / "Default". It is on a scaled 6016x3384 @144 mode now.
8. OBS: open, **not streaming**. Switch away from the scene with the "PS5" source to your fallback scene (or quit OBS) for steps 1-5. Mute monitoring of "PS5 Audio".
9. Quit the BlackHole audio helper if it is running (it also reads the Elgato).
9b. Unlock the Mac and keep both screens awake: the app refuses to start on a locked or sleeping screen (`screen is locked or ... is asleep`).
10. Build, then load the helper used in step 2:

```
cd ~/Developer/ps5-framegen
Player/build.sh
age() { python3 -c "import csv,sys,statistics as s;a=sorted({r['src_id']:(float(r['arrival'])-float(r['pts']))*1000 for r in csv.DictReader(open(sys.argv[1])) if float(r['pts'] or 0)>0}.values());print('frames',len(a),'median %.1f ms  p99 %.1f ms'%(s.median(a),a[int(len(a)*.99)]))" "$(ls -t "$1"/trace-*.csv | head -1)"; }
```

- Good: last line is `built build/PS5Player.app`.
- First run of the app asks for **Camera** and **Microphone**: click Allow. If you clicked Don't Allow: System Settings > Privacy & Security > Camera / Microphone, allow PS5Player or Terminal, run again.

## 1. K0: what the card offers (10 min)

```
Player/ps5player --gen 1 --seconds 10 2>&1 | tee Player/out/k0-formats.txt
system_profiler SPUSBHostDataType SPUSBDataType 2>/dev/null | grep -i -B2 -A12 elgato | tee Player/out/k0-usb.txt
```

- Look for: `[live] formats (N):` then one line per format, and `[live] chosen: ...`.
- Write down: every 3840x2160 line with its word **uncompressed** or **compressed** and its fps; the `chosen:` line; the USB **Speed** (want 5 Gb/s or 10 Gb/s). Same info: Apple menu > System Information > USB.
- Fails:
  - `device not found`: replug the Elgato; check OBS/Elgato Studio are not using it.
  - `in use by another application`: quit OBS and the audio helper.
  - Speed says 480 Mb/s: wrong cable or port. Change it and repeat.
  - `!!!!! NO FRAMES ... HDCP`: redo step 0.5, restart the PS5.
  - HDR (new): with PS5 HDR on, look for `Video: HDR input (PQ, tagged) tone mapped to SDR` in Terminal. Write it down. That means HDR works.
  - Picture looks grey and washed out, and that HDR line never appears: the card sends HDR without saying so. Add `--hdr pq` to every command from here on and write it down.
  - Also write down any format line that says `uncompressed 10-bit` (the card can send real 10-bit HDR).
  - `error: --seconds ... run ended with zero usable frames` (exit code 3): the card sent nothing usable; same checks as NO FRAMES.
  - Permission prompts no longer eat the 10 s: the timer starts after capture starts.
- Optional second view (1 min, logs the same card): `research/probes/capture_probe --seconds 60 --cycles 1 --csv Player/out/k0-probe.csv`

## 2. K1: frame age per format (15 min)

Start a game with movement on screen. Each run lasts 60 s and closes itself.

```
Player/ps5player --format 2160p60 --gen 1 --seconds 60 --screen LG --hz 240 --audio off --syphon off --out Player/out/k1-2160p60
age Player/out/k1-2160p60
Player/ps5player --format 2160p30 --gen 1 --seconds 60 --screen LG --hz 240 --audio off --syphon off --out Player/out/k1-2160p30
age Player/out/k1-2160p30
Player/ps5player --format 1440p60 --gen 1 --seconds 60 --screen LG --hz 240 --audio off --syphon off --out Player/out/k1-1440p60
age Player/out/k1-1440p60
```

- Write down per format: `frames`, `median`, `p99`. Frames should be about 3600 (60 fps) or 1800 (30 fps).
- Success: median between about 15 and 50 ms. The lowest median with a full frame count is today's format. Call it **BEST** below.
- Fails:
  - `requested format ... is not offered as uncompressed. ... Offered: ...`: copy the Offered list to results, skip that format. If 2160p60 is only compressed, run it once more adding `--allow-compressed` and mark it "compressed".
  - Median 0.0 ms and a `PTS not convertible` warning: the card gives no timestamps; write that down, the number is not valid.
  - Far fewer frames than expected: write the count; that format drops.
- If K0 listed an `uncompressed 10-bit` line for BEST: repeat BEST once adding `--bits 10 --out Player/out/k1-10bit` and write frames/median/p99 (10-bit is cleaner HDR but twice the USB data).
- Then PS5 HDR **off**, repeat BEST once with `--out Player/out/k1-hdroff`, write the median, turn HDR back on.

## 3. P3: the LG at 240 Hz (15 min)

```
MTL_HUD_ENABLED=1 Player/ps5player --format BEST --screen LG --hz 240 --hud on --audio off --syphon off --out Player/out/p3
```

(replace BEST with e.g. `1440p60`)

1. Terminal prints `Presenter: verified LG ... mode ...`: write the line down.
2. LG's own menu (Information): must say 3840x2160 **240 Hz**. Also System Settings > Displays shows 240 Hz while the app runs.
3. Apple's Metal HUD (small box, top right): write down whether it says **Direct** or **Composited**, and its FPS.
4. Our HUD (key **H** toggles): write down `real arrival->presented p50 / p99`, `misses`, `no presentedTime`. The same numbers print in Terminal after **Esc**.
5. Press **S** (sync off). Pan the camera fast for 20 s. Tearing (a horizontal break line)? yes/no. Write the p50 again. (The p50/p99 window restarts when you press S; wait a few seconds before reading it.) Press **S** to go back.
6. **Esc** quits and puts the display mode back.

- Success: 240 Hz, "Direct", p50 under about 6 ms, picture smooth.
- Fails:
  - No picture / black: check the LG is on input 2; run again without `--hz 240` (default is already 240) and with `--screen builtin` to see if the app works at all.
  - Wrong Hz or `mode` error: redo step 0.7, then cross-check with `research/probes/present_probe --seconds 10 --screen LG --display-mode hz:240 --link-hz 240` and copy its last lines.
  - "Composited": write it down (costs about 4 ms); carry on.

## 4. Picture (15 min)

```
Player/ps5player --format BEST --screen LG --hz 240 --hud on --audio off --syphon off --out Player/out/picture
```

Keys: **G** generated frames on/off, **R** real only, **2** = 2x, **4** = 4x, **[** **]** warp strength down/up.

1. Fast camera pan: flip **G** on and off. Smoother with it on? Any wobble at screen edges or around the HUD/minimap?
2. Character close-up, slow walk: watch flat clothing. The "ripple" seen on test clips was fixed overnight; some softness or a faint wobble on big flat moving surfaces can remain. Note how it looks (none / faint / distracting) and whether **[** twice helps.
3. Press **4** for one minute (experiment: in tests its first in-between frame is often not ready in time, so expect misses). Better, same or worse than **2**? Write `misses` from the HUD.
4. HDR brightness (PS5 HDR on): if the picture looks too dark, quit and run again adding `--hdr-white 150` (lower = brighter; default 100). Too bright or flat: `--hdr-white 250`. Highlights (sun, lights) clipped white: set `--hdr-peak` to the max brightness you chose in the PS5 HDR calibration (default 1000). Write the values you like.
5. Score each 1-5 in results. Esc.

## 5. Sound (20 min)

LG speakers first (select the LG as the Mac's sound output, or use `--audio-out`):

```
Player/ps5player --format BEST --screen LG --hz 240 --hud on --syphon off --audio-out LG --out Player/out/sound-lg
```

1. Fire a gun in game (flash + bang) several times. A clap test is not needed.
2. Sound late: press **Z** (earlier, 1 ms). Sound early: press **A** (later). Shift+A / Shift+Z = 10 ms.
3. Write down the trim that looks right (HUD audio line, "added ... ms") and `underruns`. Esc.

Then AirPods (connect them first):

```
Player/ps5player --format BEST --screen LG --hz 240 --hud on --syphon off --audio-out AirPods --out Player/out/sound-airpods
```

4. Write down the HUD audio line, especially `audio late by N ms`. That lag cannot be trimmed away. A "delay picture to match AirPods" switch: (not available).
5. Is it playable by ear? yes/no.

- Fails: no sound = wrong `--audio-out` name (the error lists devices) or Microphone permission denied; crackle = add `--audio-buffer 256`.

## 6. K3: Syphon into OBS (15 min)

```
Player/ps5player --format BEST --screen LG --hz 240 --hud on --blackhole on --out Player/out/k3
```

1. OBS: make a **new test scene**. Sources > + > **Syphon Client** > source "PS5 Capture" (app PS5Player).
2. Leave it 10 minutes. Play normally.
3. Compare colour with a screenshot of the old "PS5" source: same / darker / washed out. (With PS5 HDR on, the old source may itself look washed out; ours should look normal.)
4. OBS > View > Stats: write "Frames missed due to rendering lag" and "Skipped frames" at start and end.
5. HUD: write `misses` and p99 at the end. Does game sound reach OBS through BlackHole? yes/no.
6. Esc, start the app again: does the OBS source come back by itself? yes/no.

- Success: colour same, lag frames barely move, source reconnects.
- Fail: "PS5 Capture" not listed = the app is not running or was started with `--syphon off`.

## 7. iPhone 240 fps, button to picture (30 min)

1. iPhone: Settings > Camera > Record Slo-mo > **1080p at 240 fps**. Use the **0.5x** lens. Prop the phone so the controller button and the LG are both in frame.
2. Pick an action with an instant visible result (weapon fire, or menu up/down).
3. Film 3 clips, **30 presses each**, one press per second:
   - A: LG on input 1 (passthrough).
   - B: LG on input 2, app running, press **R** (real only).
   - C: same, press **2** (gen 2x).
4. Counting: AirDrop the clips to the Mac, open in QuickTime, step with the arrow keys. Count frames from "button fully down" to "first change on the LG". Each frame = **4.17 ms**.
5. Write down per clip: all 30 counts (or at least median and the 2 worst). Mac path minus passthrough = what the app adds.

- Fail: button moment unclear = move the phone closer.

## 8. Send back and restore (10 min)

Send to the lead:
- `results.txt`
- `Player/out/k0-formats.txt`, `Player/out/k0-usb.txt`
- folders `Player/out/k1-*`, `p3`, `picture`, `sound-*`, `k3`
- the 3 iPhone clips (or the counts), a photo of each HUD if easier than typing

Restore:
1. **Esc** in the app (quits and restores the display mode). If it ever hangs: Ctrl-C in Terminal (it force-quits by itself 5 s later if a clean stop is stuck; the display mode should come back either way: macOS reverts an app-only display mode when the app exits). Last resort: Ctrl-\.
2. System Settings > Displays > LG: put your usual resolution back if you changed it in step 0.7.
3. OBS: delete the test scene, switch back to the scene with the "PS5" source, unmute "PS5 Audio" monitoring.
4. Start the BlackHole audio helper again the way you normally do.
