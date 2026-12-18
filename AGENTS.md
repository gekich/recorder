# Notes for coding agents and contributors

What the code needs you to know before changing it. What the app does and how it is laid
out is in [README.md](README.md); the design of each class is in the doc comment at the
top of its file. Read that comment before editing a file.

## Build and check

- SwiftPM only, no Xcode project. `./build.sh` builds a release and assembles a signed
  `Recorder.app`; `swift build` alone is enough to see whether it compiles.
- `Package.swift` sets **Swift 5 language mode** on a Swift 6 toolchain. The capture classes
  are written for it (`@unchecked Sendable` + locks, not strict concurrency). Don't switch
  the language mode as a side effect of another change.
- There are no automated tests. A change to capture or mixing is checked by hand: record
  with audio playing and someone speaking, then open `audio.m4a` and confirm desktop audio
  is on the left, the mic on the right, and the two are in sync. For device handling, plug
  or unplug headphones or switch the microphone mid-recording.
- Logs: `log stream --level info --predicate 'subsystem == "io.github.gekich.Recorder"'`
  (categories `SystemAudioTap` and `MicCapture`).
- With the default ad-hoc signature, macOS asks for the Microphone and System Audio
  Recording permissions again after every rebuild. Put a signing identity in
  `.codesign-identity` (see `build.sh`) to keep them.

## Rules the code depends on

- **The system-audio IOProc is a hard realtime thread** (~10 ms deadline). In it: no
  allocation, no locks, no file I/O, no `AVAudioFile.write`, no Swift code that may allocate
  (array growth, string formatting, closures capturing new state). It only copies into
  `FloatRingBuffer`; the writer thread does the disk work. Breaking this shows up as clicks
  at every buffer boundary, not as a crash.
- **Never hardcode an input sample rate or format.** Read it from the device. Bluetooth
  mics run at 16 kHz and other rates, and `AVAudioEngine` asserts on a mismatch.
- **Core Audio start/stop can block for seconds** while a device connects or disconnects.
  Capture start/stop runs on `RecorderModel.captureQueue`, never on the main thread.
- **`RecorderModel` is `@MainActor`.** Audio-thread callbacks (`onLevelDB`, `onFatalError`)
  hop to the main queue before touching model or UI state.
- **Device events are hints, not commands.** `MicCapture` reacts to every device or
  configuration change only by scheduling `reconcile()`, which rebuilds the engine only if it
  stopped or is on the wrong device. Rebuilding directly on `AVAudioEngineConfigurationChange`
  loops: a freshly bound engine posts one right after it starts.
- **A rebuild keeps appending to the same file**, resampling to the file's rate and filling
  the gap with silence. Both streams must stay aligned to wall-clock time, because
  `StereoMixer` aligns them only once, by each stream's first-sample host time.
- **Raw files are never modified or deleted by the mixer.** `desktop.caf` and `mic.caf` are
  the crash-safe copy; `audio.m4a` is derived from them on Save.
- **Channel convention is fixed:** left = desktop/system audio, right = microphone.

## Things that must change together

- The bundle identifier `io.github.gekich.Recorder` appears in `Info.plist`, `install.sh`,
  the `Logger` subsystems and the dispatch-queue / thread labels. macOS keys preferences and
  privacy grants by it, so changing it resets them for every user.
- The recordings folder `~/Documents/Recordings` is spelled out separately in
  `Shared.swift` (where recordings are created), `RecordingsLibrary.swift` (the recent list)
  and `install.sh` (which refuses to install mid-recording).
- A new, removed or renamed source file goes into the "Project structure" list in
  `README.md`; a user-visible feature change goes into its "Features" list.

## Commits and releases

- Commit subject in the imperative, describing the user-visible effect ("Show length and
  size of recent recordings"). The body explains why and any non-obvious behaviour.
- Releases are cut by pushing a `vX.Y.Z` tag (semver, still `0.x`). The CI workflow
  `.github/workflows/build.yml` sets the app version from the tag, builds, and publishes
  the release with the zipped app. Keep `CFBundleShortVersionString` in `Info.plist` at the
  latest released version.
