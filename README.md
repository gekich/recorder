# Recorder

Based on [tobi/recorder](https://github.com/tobi/recorder).

A lightweight, simple, native macOS **menu-bar app** that records what you hear and what you
say with one click. It captures **two audio sources at once** and mixes them into a single
stereo file:

- **Desktop / system audio → Left channel** (everything played through your speakers or headphones)
- **Your microphone → Right channel** (you, and anyone physically with you)

Simple on purpose: one click to record, one to save. No accounts, no setup beyond two
permission prompts, no network access. Lightweight: pure Swift / SwiftUI, a ~2 MB `.app`
with no Dock icon and no external dependencies (no ffmpeg, no runtimes). It records and
nothing else: what you do with the audio afterwards (listen, edit, transcribe) is up to
whatever tool you prefer.

---

## Why two channels?

Most recorders give you one mono mix. By hard-panning **system audio left** and **your mic
right**, the sources stay cleanly separated:

- You can mute or solo either side in any audio editor.
- Any later processing (transcription, diarization, noise removal) can treat "the other
  side" and "you" separately — the channel already tells who is speaking.
- It survives crashes: each source is written to its **own raw file continuously**, and the
  stereo mix is produced only when you hit Save. A crash loses at most a fraction of a second.

---

## Features

- **One-click Record / Pause / Save / Discard** from a compact menu-bar panel (`⌘R` records
  while the panel is open).
- **Live level meters** for both channels (desktop L, mic R).
- **Recent recordings**: the last few recordings in the panel, even after a relaunch, each with
  its length and the space its folder takes on disk (raw files included). A length marked `~` is
  an estimate: it comes from the raw files, or from the folder's timestamps when the files
  can't be read. Drag a recording out to drop `audio.m4a` into another app; the `⋯` menu copies
  the file, reveals the folder, or deletes it — permanently, after a confirmation.
- **Silence auto-stop**: saves and ends a recording after a configurable period of silence on
  both channels (default 5 min, threshold −50 dBFS), so a forgotten recording doesn't run
  forever. Configured in **Settings…** (`⌘,`).
- **Microphone choice**: record from a specific input (e.g. the Mac's built-in mic while
  listening on AirPods, so they stay in high-quality playback mode) or follow the system
  default. Chosen from the Microphone row of the panel, also mid-recording; if the chosen mic
  disconnects, recording continues on the system default and switches back when it returns.
- **Resilient to device changes**: capture start/stop runs off the main thread, so a Bluetooth
  or USB device connecting or disconnecting mid-recording doesn't freeze the app.
- **System-audio watchdog** that rebuilds the Core Audio tap if macOS's known process-tap
  regression makes it go silent mid-recording.

---

## How it works

| Concern | Approach |
| --- | --- |
| **Desktop audio** | Core Audio **process tap** (`CATapDescription` + `AudioHardwareCreateProcessTap`) wrapped in a tap-only private aggregate device, driven by an IOProc. Needs only the *System Audio Recording* permission — **not** Screen Recording. |
| **Microphone** | A separate `AVAudioEngine` input tap. Format is read from the device (never hardcoded — Bluetooth mics report odd sample rates). |
| **Two captures, merged on Save** | Each source streams to its own raw `.caf`. They're aligned (via first-buffer host-time skew), resampled to a common 48 kHz, interleaved (L = desktop, R = mic), and encoded to AAC `.m4a` only on Save. The raw files are kept. |
| **Realtime safety** | The IOProc runs on a hard-realtime thread (~10 ms deadline). It does **memcpy only**, into a lock-free single-producer/single-consumer [ring buffer](Sources/Recorder/FloatRingBuffer.swift); a background thread drains the ring to disk. No `malloc`, no file I/O on the audio thread — which is what eliminates the buffer-boundary clicks a naive `write()`-in-the-callback design produces. |

---

## Requirements

- **macOS 15+** (the realtime ring buffer uses the `Synchronization` module's `Atomic`).
- **Xcode 26 / Swift 6.x** to build. Developed and tested on macOS 26, Apple Silicon.

---

## Build & run

```sh
./build.sh           # swift build -c release, then assemble + sign Recorder.app
open ./Recorder.app  # launches as a menu-bar item (no Dock icon)
./install.sh         # build, quit the running copy, install to /Applications, launch
```

`install.sh` is the way to update the copy in `/Applications`: it quits the running Recorder
before replacing the bundle and launches the new one from there, which is the copy the
permissions were granted to. It refuses to run while a recording is in progress (the app has
a file open for writing under `~/Documents/Recordings`), since quitting would cut it short.

You can also open `Package.swift` in Xcode and run from there.

The app is **non-sandboxed**. By default `build.sh` signs it **ad-hoc**, and macOS ties the
permission grants to the code signature, so every rebuild re-asks for them. To keep the grants
across rebuilds, sign with a stable identity — either export it for one build:

```sh
CODESIGN_IDENTITY="Apple Development: you@example.com" ./build.sh
```

or put the certificate name or its SHA-1 (`security find-identity -v -p codesigning`) on the
first line of `.codesign-identity` in the repo root. That file is gitignored, since the
identity belongs to one Mac's Keychain.

---

## Permissions

Granted on first use via standard system prompts (declared in `Info.plist`):

- **Microphone** — to capture your voice.
- **System Audio Recording** — desktop audio via the Core Audio process tap. This is the
  *audio* permission, **not** Screen Recording; you'll see the purple privacy dot while
  recording.

---

## File layout

Each recording lands in its own folder, `~/Documents/Recordings/{YYYY-M-D}-{HHMM}/` (with a
`-2`, `-3`, … suffix if two recordings start in the same minute):

```
desktop.caf    raw mono system audio  (flushed continuously while recording)
mic.caf        raw mono microphone    (flushed continuously while recording)
audio.m4a      stereo AAC mix — desktop = L, mic = R (produced on Save; raw files kept)
```

CAF (not WAV) is used for the raw files so long recordings don't hit the 4 GB WAV ceiling. If
the mix fails, the raw files stay and the folder shows up in the panel as "raw files only".

---

## Project structure

```
Sources/Recorder/
  RecorderApp.swift                  MenuBarExtra scene + app delegate adaptor
  AppDelegate.swift                  .accessory activation policy (no Dock icon)
  RecorderModel.swift                @Observable state machine; owns the captures and the silence monitor
  Shared.swift                       recorder state, capture result, recording-folder creation
  Preferences.swift                  typed UserDefaults wrapper (silence auto-stop, microphone choice)
  SystemAudioTap.swift               process tap + aggregate + IOProc → desktop.caf; watchdog
  FloatRingBuffer.swift              lock-free SPSC ring buffer (realtime-safe capture path)
  MicCapture.swift                   AVAudioEngine input tap → mic.caf
  AudioInputDevices.swift            input-device list and change notifications for the mic picker
  AudioMonitors.swift                RMS → dBFS metering + dual-channel silence monitor
  StereoMixer.swift                  align + resample + interleave (L=desktop, R=mic) + AAC → m4a
  RecordingsLibrary.swift            reads ~/Documents/Recordings for the recent-recordings list
  RecorderPanel.swift                the menu-bar panel: controls, meters, recent recordings
  PreferencesView.swift              Settings window content (silence auto-stop)
  PreferencesWindowController.swift  AppKit window hosting the settings (reliable from a menu-bar app)
build.sh                             build, assemble and sign Recorder.app
install.sh                           build and install to /Applications (not while recording)
make-icon.sh, icon.swift             regenerate Recorder.icns
```

---

## Out of scope (possible future work)

- Re-encoding the kept raw files to Opus/`.ogg` (the raw `.caf` files make this lossless).
- Continuous clock-drift slope correction for multi-hour recordings (the residual drift
  stays under 100 ms).
- Acoustic echo cancellation (assumes headphones; AEC would muddy the deliberate hard channel
  separation).

---

## License

[MIT](LICENSE).
