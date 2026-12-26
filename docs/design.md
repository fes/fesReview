# fesReview design

## Agreed scope

Mac-first Rust/egui app for reviewing generated children's animation. Minimal persistent text; fesTerm styling reference. Video dominates, compact transport, collapsible editable notes. Pause, step to the exact frame, dictate, save/resume. Export timestamped JSON, retain original audio, optionally include screenshots. Implement MCP after the review workflow works; defer Windows.

## Boundaries

- `src/model.rs`: portable review data, source identity, lock, recovery and atomic persistence.
- `src/ui.rs`: egui presentation and recording lifecycle; no AVFoundation calls.
- `src/backend.rs`: typed events over a private child-process stdin/stdout transport. No listener, ports or network authentication surface.
- `native/main.swift`: AVFoundation indexing/playback/capture; speech adapters. Player and recorder state live on the main thread. File indexing occurs off-thread. Transcription is asynchronous and queued.

The optional foreground controller bridge starts no helper automatically. A selection is explicitly enabled only when an executable, canonical `copilot-controller` file is bundled next to `fesreview`; it remains unavailable otherwise. CT, Creator Micro 2, and MX Creative Console select the fixed helper arguments `ct`, `micro`, and `mx-creative`. The MX Creative layer is input-only: its seven-button plan maps play/pause, previous/next frame, back/forward one second, screenshot, and dictation. Display and image/icon writes are intentionally absent.

The Rust UI creates and persists the pending note before starting the recorder. The helper receives the visible frame index, resolves the exact image and timestamp, then starts audio and acknowledges that anchor. Rust saves the acknowledged anchor. On stop, the helper closes the WAV, emits `recorded`, then starts transcription. Playback stays paused until the reviewer resumes it. Screenshots are a separate `screenshot` command targeting a frame index; they attach to the active or same-frame note, or to a new audio-less note. Transcript edits are protected from late automatic results.

The rational video presentation timestamp is authoritative. Frame index is zero-based presentation order from a full compressed-sample index. Neither wall time, recording duration, nor nominal FPS determines the note position. This first version accepts ordinary single-video-track files; multiview/composite/live/DRM media are outside scope.

Autosave uses a same-directory temporary file, file sync, atomic rename, and directory sync on Unix. A review lock prevents multiple writers. Unsupported versions, malformed JSON, unsafe attachment paths and mismatched video digests fail without rewriting the manifest. Interrupted recordings/transcriptions remain visible for retry. Audio may need repair after a process or power failure during an active WAV recording; finalized recordings remain usable.

## iOS and iPadOS

The SwiftUI target in `ios/` uses AVPlayerLayer directly. Both platforms compile `native/ReviewMedia.swift` for presentation-order indexing and file transcription. The mobile app keeps an offline copy per SHA-256 digest in its sandbox and uses a single scene to own the session. Imports validate source identity, frame anchors and relative attachment paths before merging. The share sheet receives a ZIP built from the manifest and referenced attachments. The movie stays local. The simulator check hands this archive to the desktop Rust reader.

### Frame markup

Version 1 notes can include `markup` and `original_screenshot`. A marked note uses `screenshot` for the composite so existing image consumers see the intended feedback. The clean image and composite are different relative PNG paths. The optional layer is an ordered array of marks, each with a UUID, kind (oval, arrow, pen, text), ink, size, points and text. Points are [x, y] fractions from the oriented frame’s upper left. The renderer scales from a logical short side of 600 units and uses the same drawing code on screen and in the PNG. Selection outlines are editor-only.

The editor freezes the rational frame anchor before decoding. Done writes new images to unique paths before atomically switching the manifest, preserving any transcription that arrived while editing. Removing the last mark returns the clean path to `screenshot`. The desktop reader stores the layer as JSON to preserve it across saves and displays the composite on request. Old clients that discard unknown fields lose editability on re-save.

## Transcription

Prefer SpeechAnalyzer/SpeechTranscriber on macOS 26, with a downloadable system-managed model and current system locale. Earlier macOS uses SFSpeechRecognizer only after both `supportsOnDeviceRecognition` and `requiresOnDeviceRecognition` are true. Unsupported configurations report the failure and retain audio. No silent cloud fallback. Native adapter can be replaced for Windows or a local model later.

API references: [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer), [Apple's introduction](https://developer.apple.com/videos/play/wwdc2025/277/), [on-device requirement](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition). Theme reference: [fesTerm theme](https://github.com/fes/fesTerm/blob/main/crates/festerm-ui-egui/src/theme.rs).

## MCP follow-up

Expose the same UI application command dispatcher: open, play/pause, seek, frame step, current state, list/get/update notes, screenshot, export and next/previous note. Commands must control the visible player, with one owner for recording state. Put MCP in a separate adapter, not inside native media code. Record commands must retain visible recording indication. Decide supported transport, authentication and the ChatGPT-to-local-Mac connection separately; an MCP implementation alone does not provide that connection. No MCP server is shipped in this milestone.
