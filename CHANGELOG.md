# Changelog

## 0.5.0 — 2026-12-04

VR overlay, network checks, and a long list of session-stability fixes. Freezes are better understood but not solved; see Known issues in [release status](docs/release-status.md).

- Stream: with foveated encoding on, the bridge re-renders every frame at the exact size the encoder accepts, so any render scale works with it (OXRSys used to drop every frame at render scale < 100 %).
- Stream: when the game stops reading its connection (a freeze), the bridge skips its frame updates instead of blocking, so the headset view and the overlay keep running.
- Waiting room: low-detail dusk environment that is cheap for the headset decoder (the first version's horizon grid caused stutter).
- Overlay: hand markers and an aiming ray in the waiting room and while the wrist widget or picker is open; panel text only redraws when it changes.
- Launcher: Video settings stay editable during a session; **Apply Now** restarts only the bridge (headset and game reconnect on their own). The Video tab scrolls while connected.
- Launcher: advisory Setup checks **Using Ethernet** and **AirDrop disabled** (also detects AWDL kept alive by Handoff, Universal Control, Sidecar and AirPlay Receiver). Yellow, never blocking.
- Launcher: Steam's client manifest is read for the active branch (public beta included). The Steam/Linux client builds must match exactly; an older Linux client breaks Steam IPC and the game exits.
- Launcher: Stop terminates the bridge, tracker service and freeze watcher before stopping audio; audio start/stop can no longer lock up the launcher, and a stuck capture can't keep the next session silent.
- Launcher: the headset microphone stays on the virtual microphone when output devices change (e.g. AirPods connecting used to route it into your ears).
- Launcher: Request Access opens the right Privacy pane when macOS has an earlier decision on record.
- Launcher: links VRChat's OSC folder where the bundled VRCFaceTracking looks for avatar parameters, so face tracking drives avatar parameters again (not only VRChat's built-in eye tracking). The VRCFT source now looks there directly.
- Trackers: live list with model (Vive 2.0 / 3.0), battery and a "moving" dot to identify trackers; dropdowns show the model. Manual-alignment errors describe the controller/tracker pair instead of "head".
- Freeze watcher follows the newest bridge log (it went blind after a bridge restart).
- Packaging: `--version`, `--build-number`, `--bridge`; the launcher shows its version.

### Earlier 0.2.16 work included in 0.5.0

- VR overlay (bridge): wrist widget on the inside of the left wrist that fades in when turned towards your face — time, game fps / freeze timer, headset (adb), Mac and Lighthouse tracker batteries, Wi-Fi and stream stats, buttons for panels and a hold-to-confirm force-quit once a freeze has been captured. See [docs/vr-overlay.md](docs/vr-overlay.md).
- VR overlay: live Mac window and display panels (ScreenCaptureKit). Point to move the cursor, trigger to click/drag, B/Y right-click, stick scrolls; grip grabs, two hands resize; toolbar anchors to world, either hand or head. Controller input used by the overlay is hidden from the game.
- Bridge: while an overlay is visible the bridge composites each frame itself, re-projecting the newest game image to the current head pose so panels stay steady at the headset rate.
- Bridge: calm dusk "waiting room" with a status card replaces the red/blue test pattern (the overlay-off fallback is a plain dim gradient).
- Tracker service: per-tracker battery and tracked state in `status.json`.
- Launcher: overlay toggle and Accessibility shortcut in the Video tab; packaging accepts `--bridge`.

- Game runtime: staging readbacks are mapped with `DO_NOT_WAIT`, so a slow or stuck GPU drops frames instead of blocking the game's render thread and the runtime lock. Falls back to blocking maps automatically if the driver does not support it.
- Game runtime: haptics are queued to the sender thread instead of being sent from the game thread while holding the runtime lock behind a multi-megabyte frame send.
- Game runtime: no per-pixel alpha pass on the render thread (the bridge layer is opaque and the stream is video).
- Game runtime: paces the free-running frame clock while the bridge is disconnected instead of spinning.
- Frame watchdog: allocation-free stall reports in `vrconmac_watchdog.log` with the active stage, runtime-lock owner, loader-lock owner, heap/CRT/loader-lock probes, and instruction pointers plus return addresses of the render, input and frame-wait threads (all threads at 12 s). 10 s performance heartbeat in `vrconmac_xr.log`.
- Launcher: freeze watcher samples the game, render server, wineserver and bridge, and collects logs into `Sessions/<id>/Freeze-<time>/` when frames stop.
- Launcher: restarts a crashed tracker service up to three times per session.
- Launcher: video tab warns when the stream resolution only upsamples the render scale, and about foveated encoding at reduced stream resolution.
- Tracker service: a report timestamp more than 1 s behind the filter is clamped and logged instead of aborting the service.
- Packaging bundles the repository runtime builds after checking their hashes against the launcher (`scripts/update-runtime-hashes.py`).

## 0.2.15-preview.1 — 2026-11-21

First publication of the VRonMac source tree. The compiled app was published as an experimental prerelease on 2026-11-22.

- Native SwiftUI setup and session launcher.
- Windows VRChat through Steam, NotProton and Voile.
- Quest Wi-Fi VR streaming with audio and headset microphone.
- Native Lighthouse full-body tracking and calibration.
- Quest Pro face/eye tracking via OSC.
- Setup recovery, payload verification and launch diagnostics.
- Frame watchdog for investigating intermittent freezes.
- Current launcher and full-body sources promoted into the public source layout.

Bundled dependency redistribution checks remain outstanding. Intermittent crashes and freezes remain under investigation.
