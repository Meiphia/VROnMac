# VR overlay

The bridge draws an XSOverlay-style overlay that only you see in the headset. VRChat's desktop window and stream captures are unaffected.

## Wrist widget

Turn the inside of your left wrist towards your face. The widget shows:

- the time
- game fps, or a freeze timer when the game stops sending frames
- headset battery (read over adb when the Quest is reachable), Mac battery and Lighthouse tracker batteries
- Wi-Fi signal and link rate, stream bitrate and latency, tracker phase

Point with your right controller and pull the trigger to press a button: **+ Window**, **+ Display**, **Hide/Show** panels, **Bring panels here**, and **Hold: force-quit game**. Force-quit becomes available 15 s into a freeze, after the freeze watcher has saved its diagnostics.

## Panels

| Input while pointing at a panel | Action |
| --- | --- |
| Point | Moves the Mac cursor |
| Trigger | Click; hold to drag; pull twice for a double-click |
| B / Y | Right-click |
| Thumbstick | Scroll |
| Grip | Grab the panel; while held, thumbstick pushes or pulls |
| Grip with both hands | Resize |

The toolbar under a hovered panel anchors it to the world, the left hand, the right hand or the head. It also resizes the panel (−/+), changes opacity and closes it. Whatever input the overlay is using is hidden from the game.

Clicking needs **Accessibility** access for VRonMac (Video tab → Allow…). Capturing needs **Screen & System Audio Recording**.

## Settings

`~/Library/Application Support/VRonMac/overlay.json` is created on first run:

```json
{ "wristHand": "left", "wristFace": "inner", "wristOffset": [0.035, 0.0, 0.10],
  "wristWidth": 0.12, "captureFps": 30, "maxCaptureEdge": 2560 }
```

`wristFace: "outer"` puts the widget on the back of the wrist like a watch. Turn the overlay off with the launcher toggle, `--no-overlay` or `VRONMAC_OVERLAY=0`.

## How it renders

While nothing in the overlay is visible, the bridge forwards game frames exactly as before. When something is visible, or no game frames are arriving, the bridge composites the frame itself. It rotationally re-projects the newest game image to the current eye pose and draws the panels on top at the headset rate. Source: `tracking/lighthouse/fullbody/bridge/src/overlay.mm`. Offscreen preview: `tracking/lighthouse/fullbody/bridge/tools/overlay_preview.mm`.
