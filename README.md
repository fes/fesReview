# fesReview

[Set up Productions](docs/production/SETUP.md) to review scripts, assets, models, casting, cuts and projection layers by show, season and episode. On iPhone or iPad, choose **Productions → Connect folder** to open a prepared exchange. Standalone reviews still work.

[Use a Mac with a synchronized review folder](docs/production/SETUP.md#mac-control-with-a-synchronized-review-folder) to review offline on multiple devices and collect verified feedback privately.

A small video review app: pause, find the frame, speak a note, continue.

Rust + egui, macOS first. Uses fesTerm's dark surfaces and cyan accent, a video-first window, one transport strip, and a collapsible notes panel. MCP and Windows support are later milestones.

## iPhone and iPad

Open [the Xcode project](ios/fesReview.xcodeproj) for iOS 17 or later. [Install and review on mobile](ios/README.md) covers offline video imports, dictation, frame capture and moving reviews between iOS and macOS. The apps share presentation-time indexing, on-device speech adapters and the version 1 review format. On iOS you can [recover and back up local reviews](ios/README.md#resume-or-recover-a-review) and [compare takes or recut a single-track OpenTimelineIO project](ios/README.md#review-an-opentimelineio-project).

## Review packages and Screening

Double-click a `.fesrev` file in Finder or tap it in Files. The package is a ZIP snapshot of the review, including its recordings and stills. Keep the movie separate. Earlier `.fesreview.zip` snapshots also open through **⌘O** on Mac or **Open Review Package** on iOS. The unpacked working directory still uses `.fesreview`.

On Mac, place the original movie alongside the package or locate it when prompted. The app verifies the movie fingerprint. Package edits autosave to a separate working copy in `~/Library/Application Support/fesReview/Packages`. Reopen the same package to resume. Use **⋯ → Export Review Package…** and choose a new filename to send your edits.

On iPhone or iPad, [open a package](ios/README.md#open-a-review-package) to read the notes even without the movie. For clean playback, tap the play-in-a-rectangle button to enter [Screening](ios/README.md#screening). Tap the picture and choose **Done** to return to the same frame.

## Build on a Mac

Requires Rust stable, Xcode 26 or newer (including its selected command-line tools), and macOS 14 or newer. macOS 26 uses Apple's SpeechAnalyzer; earlier systems use on-device-only SFSpeechRecognizer when supported by the system language. No API key is needed. Speech model installation may require an internet connection; feedback audio is not submitted to a cloud transcription provider.

```sh
git clone https://github.com/fes/fesReview.git
cd fesReview
./scripts/build-macos.sh
open dist/fesReview.app
```

The development bundle is ad-hoc signed, not notarized. Open the bundled app rather than `cargo run` so macOS sees the microphone/speech usage descriptions and the adjacent native helper. CI builds an Apple Silicon app archive; it is not a universal binary. Building locally targets the local Mac's architecture.

## Review

- **⌘O** opens an MP4/MOV/M4V file. Choose the parent folder for the review on first use.
- **Space** plays/pauses. **Home / End** go to the first / last indexed frame. **← / →** step one frame (actual video presentation timestamps); **⇧← / ⇧→** (or **⌃**) jump one second. The transport has matching controls. Navigation pauses playback.
- **R** (or **● Dictate**) pauses and starts dictating a note; press it again to stop. Playback stays paused; press Space to continue. The first recording may show a macOS microphone permission dialog: wait for the red Recording indicator before speaking.
- **S** (or **Screenshot**) saves the full-resolution current frame. While dictating it attaches to that note; otherwise it attaches to a note already on this frame, or creates a screenshot-only note you can type into.
- Click a note's timestamp to return to its frame. Edit its transcript directly; **↻** retries failed/interrupted transcription from the retained WAV.
- On iPhone and iPad, [Open Folder and Save](ios/README.md#open-and-save-beside-a-video) load and update the review beside the original movie. Changes also autosave locally.
- On iPhone and iPad, use the [frame markup editor](ios/README.md#mark-up-a-frame) for circles, arrows, sketches and text. On the Mac, **View markup** displays the attached image, **Show original** returns to the clean frame, and playback clears the preview. Edit individual marks on iPhone or iPad.
- The **⋯** menu lists the shortcuts and reveals the review folder.

Notes autosave to `video.ext.fesreview/review.json`, alongside `audio/*.wav` and optional full-resolution `frames/*.png`. Share the complete review folder with the animation workflow. The video itself is not copied. Reopening the same video with its review folder restores the notes; when the folder is elsewhere, choose that same parent again.

Each note includes a zero-based presentation-order frame index, an exact rational timestamp (`value / timescale`), convenient seconds, transcription state/text, and relative attachment paths. A SHA-256 digest binds the review to that exact source video. Variable-frame-rate footage is indexed rather than assigned an estimated `seconds × fps` frame number.

### Foreground controllers (not shipped)

The macOS app has an optional bridge for fixed Loupedeck CT, Creator Micro 2, and MX Creative Console review input. Current builds do not include a controller helper and show **Controller unavailable** in **⋯**. Native device adapters have not been qualified; do not distribute a helper yet. MX Creative selection is input selection only: it does not start automatically, write to the display, or provide icons.

With a qualified helper bundled as the executable, non-symlink sibling `Contents/MacOS/copilot-controller`, the menu would allow explicitly selecting one controller at a time, initially **Off**. Nothing is saved. The app accepts input only while its review window is focused and ready, and discards queued input on focus loss or review transitions. It launches a fresh child on resume. The helper must not replay startup or buffered hardware events into the new session.

The private child command is `review-input --device ct`, `review-input --device micro`, or `review-input --device mx-creative`. The planned MX Creative seven-button mapping is: play/pause, previous frame, next frame, back one second, forward one second, screenshot, and toggle dictation. Display content and button icons remain outside this layer. Stdin is closed; stdout carries only newline-terminated JSON objects with a single `action` field: `toggle_play`, `seek_start`, `seek_end`, `back_one_second`, `forward_one_second`, `screenshot`, `toggle_dictation`, `previous_frame`, or `next_frame`. The app accepts no commands, extra fields, or non-protocol stdout. The bridge uses no listener, global input monitoring, or injection. Tests use a synthetic Rust helper only.

Original, standalone SVG candidates for play/pause, first/last frame, one-second seeking, screenshot, and dictation are in [assets/mx-keypad-icons](assets/mx-keypad-icons), with meanings, previews, and acceptance criteria in [the icon asset notes](docs/mx-keypad-icons.md). They are UI source assets only: fesReview neither loads nor writes them to hardware.

## Validation

```sh
cargo test --all-targets
cargo clippy --all-targets -- -D warnings
cargo fmt --check
python3 scripts/test-mx-keypad-icons.py
./scripts/build-macos.sh
python3 scripts/smoke-macos.py
```

Rust tests cover actions and recording state, recovery, source-version mismatches, concurrent writers, safe attachment paths, and failed-save preservation. The macOS smoke test creates a variable-frame-rate movie and checks real decoding, playback pause, rapid stepping, visible-frame screenshots, seeking, and bounds. Microphone permissions, speech model downloads, transcription quality, playback sound, and interactive UI still need a hands-on Mac acceptance pass; see [the checklist](docs/acceptance.md).

Current limits: indexing reads the complete video before playback; preview frames cross the helper pipe as PNG at up to 30 Hz and 1280 px wide (full-resolution note screenshots are preserved). This favors a straightforward first implementation over high-resolution playback efficiency. Open another video after pending transcriptions finish; closing during transcription retains audio and marks the note recoverable on reopening.
