# 0.5.0 release status

Prepared on 2026-12-04 from the development setup (M4 Pro, macOS 27, Quest Pro, Lighthouse 2.0 with Vive Tracker 3.0s) and published as a preview release.

## Scope

Native Mac launcher, Quest client, OpenXR bridge/runtime, VR overlay (wrist widget, Mac window and display panels), audio and microphone, Lighthouse full-body tracking, Quest Pro face/eye tracking over OSC, game preparation, and freeze diagnostics.

VRChat in VR with full-body tracking, face tracking, audio and microphone has been used on the development setup. EAC and Steam compatibility depend on their current upstream behavior; no future compatibility is guaranteed.

## Steam build requirement

The Mac Steam client and the Linux Steam client used inside the game environment must be the **same build**; with mismatched builds Steam's IPC fails and VRChat exits immediately. Setup → Steam compatibility shows whether they match.

On 2026-12-04 Valve's Mac client is 1794536281 while the newest Linux client is 1792618285, so a freshly updated Mac Steam cannot launch games until Valve publishes the matching Linux client. Options: wait for Valve (then press Set Up), or roll Mac Steam back to 1792618285 and block its self-update with a `steam.cfg` (`BootStrapperInhibitAll=enable`). Delete the `steam.cfg` again once the Linux client catches up.

## Recommended setup

- Mac connected to the router by **Ethernet**; Quest on 5/6 GHz Wi-Fi near the router.
- **AirDrop off**, and Handoff / Universal Control / AirPlay Receiver off while playing: they keep AWDL active, which periodically retunes the Mac's Wi-Fi radio and shows up as stutter. Setup shows both as advisory checks.
- Stream resolution 100 % so foveated encoding is used.

## Known issues

- **Freezes:** the game occasionally stops (picture and sound). A capture on 2026-12-04 shows every game thread parked in the Linux-compatibility layer's signal wait right after a garbage-collector heap expansion, which points at thread suspend/resume in that layer. The headset view and overlay keep running; use the wrist widget's force-quit after ~15 s (diagnostics are saved first).
- **Crash while loading a world:** one Unity crash on the asset-loading thread (execute fault on its own stack) while joining a world.
- **Login screen never appears** on some launches (VRChat's UI style system finishes late; the log shows "initialized before the style engine finished loading"). Quit and relaunch VRChat.
- About 40 s of every launch is VRChat's remote-config request; under investigation.
- The overlay has only been tested on the development setup. Typing into Mac windows from VR isn't supported yet.
- Rebuilding/updating the launcher is treated by macOS Local Network privacy as a new app: toggle VRonMac off and on in Privacy & Security → Local Network if the headset doesn't connect after an update.
- No clean-Mac install test yet. Native components require macOS 27.

## Binary publication

The compiled app is available as [0.5.0](https://github.com/Meiphia/VROnMac/releases/tag/v0.5.0), with a source archive and SHA-256 checksums. The dependency checks below, carried over from 0.2.15, remain outstanding.

The bundled native OSC codec was rebuilt from a SimpleRustOSC snapshot that has no license file or Cargo license declaration. Redistribution permission must be established, or the dependency replaced and the resulting face tracking path tested.

The complete media payload also needs a component-by-component license and corresponding-source inventory, including its Wine/GStreamer/FFmpeg libraries. Source patches are retained under patches/media and patches/graphics. Those patches alone do not form a complete corresponding-source distribution for every binary in the bundle.

0.5.0 is signed with the project's self-signed "Meiphia" certificate. macOS keeps permissions (Screen Recording, Accessibility, Local Network) across updates signed with the same certificate, but the app is not notarized, so Gatekeeper asks for confirmation on first open.

## Source publication

The public repository contains the current launcher, tracking/calibration code, modified libsurvive source, Eigen snapshot, runtime source, and relevant media/graphics patches. It excludes game files, Steam binaries, user environments, caches, device captures, signing keys, generated binaries, and the unlicensed SimpleRustOSC snapshot.

Repository source is published under the license applicable to each file. Bundled upstream snapshots retain their notices. The build instructions identify the remaining externally supplied inputs.
