# fesReview for iPhone and iPad

[Set up Productions](../docs/production/SETUP.md) to review scripts, assets, models, casting, cuts and projection layers by show, season and episode. On iPhone or iPad, choose **Productions → Connect folder** to open a prepared exchange. Standalone reviews still work.

## Install on your device

1. Open **ios/fesReview.xcodeproj** in Xcode 26 or later on a Mac. Keep the adjacent **native** directory in place. If Xcode offers to finish installing device components, let it finish first.
2. Select the **fesReview** target and open **Signing & Capabilities**. Choose your development team and leave automatic signing enabled. If your team needs a unique bundle ID, change it here.
3. Connect and trust your iPhone or iPad running iOS or iPadOS 17 or later. Enable Developer Mode if prompted. Choose the device in Xcode and press **Run** (⌘R).

The app uses SwiftUI and Apple frameworks. Xcode resolves [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 0.9.21 for ZIP import on the first build. Building it requires no Rust toolchain, API key or server. A development install is local to your device. The source ZIP contains the project and shared Swift file. It contains no movies or reviews.

## Check production across episodes

On a paired owner administrator device, tap **Production** beside the connection status. Check the last report time, then read the assignment totals and each work area’s next action. Only **Running** confirms pickup. One episode can have several assignments. Expand **History** for completed work.

A warning triangle beside **Production** signals a problem with the report or the work. In **My Work**, look under **Needs follow-up** for episodes marked **Production needs repair**. Production handles unassigned or blocked work. You can open the details without sending another request. Separate reviews remain available.

When available, **Saved responses** groups earlier editions, unconfirmed applications and holds separately from assignments. No resubmission is needed. Older reports can include these checks in the assignment totals.

To answer an exception, open it in **My Work** or from a linked episode in **Browse**. Check the show, episode and revision. Select one outcome and add a note. Check your selection above **Send decision**. Production’s description cannot expand permissions. To choose a different outcome, change the selection. Editing the note alone keeps the same outcome.

This read-only screen uses the existing direct Google Drive connection. The library and Production screens check for updates every 45 seconds in the foreground. Use **Refresh** to check sooner. A report five minutes old is marked out of date. If the library changes, tap **Sync library and refresh**. This checks your current access and retrieves the report without sending feedback. A missing report says nothing about whether workers are running.

## Compare written characters

Open a character casting ZIP directly or through **Productions → Open casting**. A text-only round needs no artwork or voice samples. Tap the character name to switch candidates. **Compare** lines up two descriptions by trait. Missing traits appear as **Unspecified**. Choose **Annotate** under a trait to leave a note. Clear its text and save to remove it.

Use **Decide** for the written character and the look. Voice decisions sit below the player. Use **More → Reason** to explain a voice choice. **Try together** previews the current character with the selected image and recording. Switching the preview never casts a vote. Share **Export Feedback ZIP** to return the ballot, reasons and field notes. In a connected production, closing the project also queues a feedback snapshot. Only the producer can promote a selection to a shared default.

Character rounds use version 2 of the casting header and ballot. Use fesReview 0.6.1 or later. Older rounds without descriptions continue to use version 1.

## Read a script aloud

From a story or direction review in **Productions**, open **Reading copy**. This view contains only the current passages in order. Select text, choose **Select All** for the entire draft and tap **Speak** in the system menu if Speak Selection is enabled in Accessibility. The operating system controls playback. The copy excludes earlier drafts, notes and review questions.

For an independent spoken reading, read every line aloud yourself before listening to other interpretations. Use **Hide for retelling** to give your own account. Opening the copy or using accessibility playback does not answer any review question.

## Playback controls

Use the center button to play or pause. Tap or drag the waveform to seek. The neighboring buttons move between voices, skip 15 seconds in an episode or step a frame in a movie. Marker arrows revisit saved times. Timelines retain shot navigation. Screening keeps the controls minimal. Short voice notes have their own play button and scrubber beside the duration.

In an episode ballot, tap a letter to play the sample. The highlighted letter is the current preview. A check identifies the choice for that role. Numeric samples keep their original number alongside the letter. Listen in full to unlock **Choose**. Jumping over audio leaves a gap. Use **Return to first unheard part** to complete the listen. Switch roles above the letters or tap **Next role**. Review all choices before confirming one ballot. A saved draft may require another listen.

## Review a casting round

Open a casting ZIP from Files or the project library. Casting opens automatically for tagged projects and supported early blind auditions. Untagged rounds use full reads and whole images. Supply cue times and pose labels in the project to enable those controls. A casting project keeps its slate fixed and opens directly into the ballot. Ordinary timelines retain Review, Compare and Edit.

- Tap a letter to audition a voice. Choose **Full read** or a timed line. **Play all** and **Play shortlist** play a sequence, and the repeat control loops it. The shortlist includes any selected winner.
- Tap a look to focus it. Switch poses when the round supplies paired art. **Try together** lets you change either the design or the voice independently. Double-tap or pinch to zoom. A design-only round stays silent.
- For voices, tap **Select**, **Shortlist** or **Pass** below the player. Tap the active decision to clear it. Open **More** to request another take, add a reason or open notes. For looks, open **Decide**. Only one candidate per group can be selected. Selecting a new winner clears the previous selection and retains its reason. A preview never casts a vote. Use **Reason** for a short explanation and **Notes** for typed or spoken feedback and frame markup.
- Votes autosave in `Review-<project ID>.fesreview/Casting.json` in the working project. Opening a ZIP creates a local working copy under **fesReview → Projects**. The original ZIP and OTIO stay unchanged.
- Choose **Share → Export Feedback ZIP** to save the ballot, reasons and attached feedback under **fesReview → Exports**. Send that ZIP to production when online. Its `feedback.json` contains the project ID, versioned casting choices keyed by shot and take, and the note index. `Notes.md` is the readable summary. Source media stays in the project.

## Open a file or folder

From **Files**, choose **Open File** for a single video (MP4, MOV or M4V), review package or project ZIP. Pick from the device, iCloud Drive or any enabled Files provider. The app works from a copy and checks the archive contents to distinguish a review from a project.

Choose **Open Folder** to find a review beside its movie, compare takes or load an unpacked OTIO timeline with its media.

## Open a review package

Tap a `.fesrev` file in Files, or choose **Open File** in the library. The picker also accepts older `.fesreview.zip` files. If a provider shows a preview, use **Open in fesReview** or save a copy to Files. To give an old package the new extension, rename a copy of `cut.mp4.fesreview.zip` to `cut.mp4.fesrev`. Leave the contents intact.

A package contains the notes, recordings and frames. With a matching offline movie, you can review the video right away. Otherwise, read the notes, play the recordings and view stills, then use **Locate Original Movie** to supply a matching copy for playback. When reviews differ, **Keep Both** preserves edits and **View Package Only** leaves the local review alone. Opening a package creates no new save link.

**Share**, **Export Notes**, **Prepare Drive Upload** and **⋯ → Save Review Package** produce ZIP-compatible `.fesrev` snapshots. Use **Save ZIP As** or **Share ZIP** for an ordinary ZIP.

## Screening

Tap the play-in-a-rectangle button on a movie or in a timeline’s Review or Edit mode. Movies also offer **⋯ → Screening**. The video plays full screen from the current position, without notes or markup. Starting at the end replays from the beginning. Tap the picture for playback controls, then **Done** to return to review paused at that position.

## Resume or recover a review

Update in place and leave the old library entry intact. On first launch, fesReview moves each ordinary movie’s working review from its private `Library/Application Support/Cuts/<fingerprint>/review` folder into **Files → On My iPhone** or **On My iPad → fesReview → Reviews**. Each `.fesreview` folder contains `review.json` and its audio and frame files. The offline movie, folder access and last frame remain private. Returning to the library or backgrounding a movie review saves the playback position for the next open.

To back up an existing review before reopening it, use **⋯ → Export Notes** on its library row. Save the package outside the app, for example in iCloud Drive. You can do this even if the video is unavailable. You can also copy the entire working folder in Files. Keep the working folder in place while reviewing.

Open the existing library entry. If the offline movie is missing or changed, **Locate Original** accepts a byte-identical copy of the original movie. A different export with the same filename will be rejected. The movie is checked by content and size. Relinking never replaces the notes.

## Use Google Drive or another file provider

Enable Drive in [Files → Browse → ⋯ → Edit](https://support.apple.com/en-us/102238) after signing in to the Drive app. A provider can allow individual files while remaining unavailable in the folder picker.

- **Existing movie** — Open its library entry. Tap **⋯ → Google Drive or Files** or use the same option in the folder prompt. Keep your existing library entry.
- **New movie** — Choose **Open File** in the library. In Files, browse to Google Drive and select the movie to import an offline copy.
- **Upload with Google Drive** — Choose **Prepare Drive Upload**. Wait for the package name and size. Open the [Google Drive app](https://support.google.com/drive/answer/2424368?co=GENIE.Platform%3DiOS&hl=en), open the destination folder and tap **+ → File upload**. Select the package under **On My iPhone** or **On My iPad → fesReview → Exports**. Confirm the location and tap **Upload**. Check Drive for completion before retrying.
- **Save or share** — **Save ZIP As** sends the ZIP to Files. When iOS grants read access, fesReview compares the destination with the verified ZIP. A matching local copy can still be waiting for cloud sync. **Share ZIP** opens the share sheet. Both keep the original ZIP in **Exports**, including after cancellation. A successful handoff does not confirm a cloud upload.
- **Existing ZIP** — Choose **Link Package or ZIP** and select the matching `.fesrev` or `.fesreview.zip`. If the provider grants access, the app checks it on reopen and **Save** updates that ZIP. Linking replaces the previous folder or ZIP link for that movie. Use **Check Linked Review** to pull changes. Conflicting edits offer **Keep Both**.
- **Copy only** — If Drive disallows linking or in-place edits, choose **Import Package or ZIP** and export with **Save ZIP As** or **Share ZIP** after editing. Importing a copy is a one-time merge. It leaves any existing save destination unchanged. When an exported ZIP already exists, link it or import its changes before replacing it.

The app verifies the movie’s content and size against the review before merging. Local autosave remains active. A single-file grant cannot discover adjacent reviews or read an OTIO media tree. Use **Open Folder** for automatic discovery and timelines. If necessary, copy the whole project to On My iPhone, On My iPad or iCloud Drive first.

## Open and save beside a video

1. In Files, put the original movie and its optional review folder together, for example `cut.mp4` and `cut.mp4.fesreview`. If you received a ZIP, tap it in Files to expand it first.
2. Tap **Open Folder** and choose the folder containing the movie. Pick a video if there are several. The app makes an offline copy and opens the matching review. The linked folder appears below the video title. If you used **Open File** or already have a video in your library, tap **Choose Video Folder** when prompted. **Work Locally** lets you continue without a link.
3. Tap **Save** above the video to write the review beside the original. Select the containing folder if prompted. The app checks the movie fingerprint before writing. A confirmation names the saved folder. Edits autosave on the device. **Save** updates the copy alongside the original movie.

The app remembers folder access when the Files provider allows it. It checks for changes when you reopen a linked video, choose **⋯ → Check Video Folder**, or save. Independent edits are combined. If the same note changed on both sides, **Keep Both** preserves both versions as separate notes. If one side deleted the note, the edited version survives. Cancel leaves both reviews unchanged. Deleting a linked note and saving also removes it from the shared review.

If the folder moved or permission expired, use **⋯ → Choose Video Folder**. Select the parent containing the movie. **⋯ → Import Review Folder** still accepts a separate `.fesreview` folder for a one-time import. For offline work, wait for indexing and any downloads to finish. Close the Mac review before saving from another device and allow your file provider to finish syncing.

## Local exports and background transfers

Each ZIP contains the review, referenced recordings, stills and editable markings. The movie is separate. fesReview checks every entry against its source before placing the ZIP in **Exports**. Exporting the same review again reuses an intact local ZIP. Changed reviews get a new filename. Files in **Exports** are snapshots and can contain older or deleted notes. Delete unneeded ZIPs in Files once you have confirmed your backup. Deleting the app removes its local exports.

For a connected review library, tap the connection status above **My Work** and enable **Background Sync** on each device you want to use. This allows iOS to refresh the current library and use its existing feedback permissions while you’re away. With a direct Google Drive connection, iOS can carry media downloads and signed feedback uploads across app suspension. Reopen and sync after a force quit. Only the matching receipt confirms delivery.

For local exports and Files transfers, fesReview requests limited background time to finish copying and verification. If interrupted, reopen the review and retry. The selected file provider manages the network upload. For an independent backup, keep a copy outside the app.

## Review offline

1. Tap the picture to play or pause. Drag the scrubber, step a frame using the inner buttons, or jump one second using the outer buttons. **⋯** includes the first and last frames. **F** is the zero-based frame index. The right-hand time is the final frame’s timestamp.
2. Tap **Dictate**, grant microphone access and wait for the red **Stop** button before speaking. Tap **Stop** to save the WAV and start on-device transcription. Playback stays paused. Tap the waveform to listen. Speech availability depends on the device and locale. Install any requested speech model before going offline. You can type or retry if recognition fails.
3. The camera captures a full-resolution PNG. It attaches to the active recording or the latest note on this frame without a still. Otherwise it creates a note. Use the pencil for a text note, tap text to edit, or tap a timestamp to jump back. The speech bubble toggles the notes list. Turning the phone sideways puts notes beside the player.

## Delete a note

Swipe left on a note and tap **Delete**, or tap **⋯** on the note and choose **Delete Note**. Swiping alone leaves the note in place. Stop dictation and let any frame capture finish first.

Tap **Undo** beside **Notes** to bring back the last deleted note, including its recording, transcript, images and editable markup. Tap again to undo earlier deletions. Undo is available while the review stays open, even when the list is empty. Returning to the video library ends that undo history. Deletions are saved immediately and new ZIP exports omit deleted notes. Previously shared copies do not change.

## Mark up a frame

1. Tap the pen in the upper left of the video to pause at the current frame. To edit a particular note, use the pen beside its timestamp. During dictation the video pen targets the recording in progress.
2. Drag diagonally across a detail to circle it. The arrow points toward the end of your drag. The freehand pen stays active for additional strokes. Use a fingertip, Apple Pencil or a primary click and drag with a mouse or trackpad.
3. Choose **Aa**, tap where the label should appear, type and tap **Apply**. The frame previews your text as you type. Labels and the note transcript are independent.
4. Use the pointer to select or drag a mark. Tap a swatch or the line weight menu to change its color or size. Choose **Edit text** for a selected label. The trash button removes just the selected mark. Undo and redo apply during the current editing session.
5. Tap **Done**. There is no separate screenshot step. The first save keeps the clean frame and a marked PNG, plus the editable marks. A new note is created only if one is needed. Cancel discards the draft. Removing the final mark and saving restores the clean screenshot without deleting the note or audio.

A marked still appears while paused. Play to see the clean video. The source movie never changes. Use the pen on the note to resume editing after reopening or importing the review.

## Share with ChatGPT, Codex or a Mac

If your Mac or Codex workspace has access to the same folder, tap **Save** and open the matching video or read the adjacent `.fesreview/review.json`. Keep its audio and frames directories with it.

For a single upload to ChatGPT, choose **⋯ → Google Drive or Files → Share ZIP** after capture and transcription finish. For the Mac app, use **Share** to AirDrop a `.fesrev` package and double-click it in Finder. It includes a version 1 review manifest, editable marks, clean and annotated PNGs for marked frames, and any referenced WAVs. Send the original movie separately only if needed.

To work directly with a legacy ZIP, unzip it into a **fresh parent directory**. Put a byte-identical copy of the original movie beside the extracted folder, for example `cut.mp4` beside `cut.mp4.fesreview`. Open that copy in the Mac app. It automatically opens the adjacent review. If the movie was renamed, adjust the review folder name to match. Keep earlier revisions separate to preserve their edits.

Swipe left on a library entry to remove the offline movie. The working review remains in **Reviews** and reconnects when you import the same movie. Deleting the app removes its entire local folder, including working reviews. Keep a separate backup.

Use the updated Mac reader to preserve editable layers. Click **View markup** on a note, then **Show original** to compare. Earlier Mac versions can read the marked PNG but may discard the new fields when saving. Keep the original ZIP if using an older Mac build.

## Review an OpenTimelineIO project

For a project ZIP, tap **Open File** in the library and pick the ZIP directly. On an empty library, the same command is on the start screen. Choose a ZIP with one project folder containing the timeline, media and any per-take reviews. Select a timeline if there are multiple revisions.

The app makes a writable copy in **Files → On My iPhone or iPad → fesReview → Projects**. Open it again under **Projects on this device**. Picking the identical ZIP reopens your working copy. A different ZIP gets a separate folder. The original ZIP stays unchanged. Tap **Share** in the project to see the working folder and timeline filename. To return feedback, use the export below. To transfer the entire editable project, save the timeline, close the project and compress the working folder in Files. Keep a backup outside the app before deleting it.

For opens longer than 0.3 seconds, the loading indicator shows the current stage as the app opens the package, reads the project and prepares playback.

### Manage local projects

In **Projects on this device**, tap **•••** or swipe left on a project.

- **Archive** hides it from the main list and keeps its files and notes on the device. Expand **Archived projects** and tap **Restore** or open the project to bring it back. Opening the same ZIP also reconnects to those edits.
- **Delete Local Copy** asks for confirmation before permanently deleting an imported working folder and all its local notes, timelines and media. Back up your changes first. The original ZIP and feedback in **Exports** are separate. Reopening the original ZIP after deletion starts from its original contents.

### Open a folder or create a timeline

If you already extracted the folder, use **Open Folder** to work in that location. ZIP import and an independently extracted folder have separate edits. Per-take feedback stays with the original takes. A rendered MP4 has a separate continuous review.

1. In **Open Folder**, choose the project directory containing a timeline and its media. Select the desired `.otio` file if prompted. For a new project, put movies in the same directory, choose **Compare or Create Timeline**, select them in order and tap **Compare Takes** for alternatives or **Create Timeline** for consecutive shots.
2. In **Review**, tap a shot to jump to it. In **Compare**, assign two takes to A and B. Switch between side by side, wipe and A/B, choose **Listen → A** or **B** independently of note scope, loop the common range, hide labels for a blind audition, rate takes and choose a favorite. Adding a voice file pairs it with the selected picture. Selecting a shorter take requires confirmation before trimming the shot.
3. In **Edit**, set the in and out frames, trim, reorder, add or remove shots. Use undo and redo within this session. **Save** updates the same timeline. If the file changed elsewhere, the app protects those changes. Use **… → Save New Revision** to create a numbered copy and continue working in it. Save new projects, added takes and edit decisions before leaving or backgrounding the app.
4. **Notes** starts with a searchable list for the whole project. Use **This shot** to narrow it. Tap a note to open its original frame. At a comparison, choose **All** for the current shot across takes, or **A** or **B** for a specific performance, then choose **Type**, **Dictate**, **Still** or **Mark up**. The selected take stays attached to its notes even when you swap sides. **All** uses the current playback take as the frame reference.
5. Notes autosave separately beside the timeline in `Review-<project ID>.fesreview/<shot ID>/<take ID>/review/`. Shot-wide notes use `all/review/` under the reference take. Notes keep their source position when shots are trimmed or reordered. Revisions share them. Saving notes alone leaves the OTIO file unchanged.

### Send feedback after working offline

1. Tap **Share → Export Feedback ZIP** from the project, Notes or an open project note. The app verifies the archive and saves a copy under **Files → On My iPhone or iPad → fesReview → Exports**. Each export is a snapshot. Export again after adding more notes.
2. When online, use **Share Feedback ZIP** or upload the saved ZIP from the Google Drive app. Check that the upload finishes in Drive. You only need to send the feedback ZIP.
3. Unzip it to read **Notes.md** and open linked recordings, screenshots and marked frames. **feedback.json** includes shot and take IDs, source frame anchors, timeline times, editable markup, ratings and selected takes. The snapshot covers the current timeline, including its alternate takes and notes outside their current trims. It excludes source media and the OTIO file. Keep the working project for further editing. The ZIP does not sync or merge edits.

### Find alternate takes

The amber bar below the playback buttons appears when at least one shot has multiple takes. Its diamonds mark the start of each comparison across the whole timeline. The white line tracks your position. Nearby diamonds are staggered vertically.

- Tap the left or right arrow to open the previous or next comparison, skipping single-take shots. The arrows stop at the first and last comparison.
- Tap a diamond or an **A/B** badge in the shot list. Tap the comparison count to pause both takes and choose by name and time. Dismissing the list leaves playback paused. Choosing a comparison from the list, diamonds, arrows or shot badges loads both takes at frame zero and waits for **Play**.
- From a single-take shot, **Compare** opens the next available pair, or the last pair if you have already passed them all. Use **+** in Review to add a take to the current shot.
- **Loop On** repeats the current pair at the end of its shared range. Tap it for **Loop Off** to stop on the last frame. This works in Side by side, Wipe and A/B. Changing the loop setting leaves the current frame and playback state alone.
- In Compare, the scrubber is local to the pair. **Review** returns to the same position in the cut. Only **Use Take** changes the selected performance.

Projects read the original media in place. Download it first for offline use. This release supports one linear video track with local relative external movie references and matching camera orientation for continuous playback. It uses embedded audio or a voice override. It does not render a finished movie. Flatten effects, gaps, transitions, nested edits and multiple tracks before import. Alternate voice settings, ratings and note references use `metadata.fesReview`. Other editors may ignore these fields. Keep the original project and review folders.

## Verification in the full repository

Run the unsigned device build with the following command.

```sh
xcodebuild -project ios/fesReview.xcodeproj -scheme fesReview -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

For the simulator check, boot an iPhone in Simulator and run `scripts/smoke-ios.sh <UDID>` from the repository root with Rust on PATH. It uses a disposable bundle and a synthetic variable-frame-rate movie. It checks playback, frame bounds, screenshot resolution, edits, recovery, invalid imports, folder access, ZIP linking and copy import, conflicts, deletion, merging and reopening both the adjacent review and the exported ZIP through the desktop Rust model. Simulator checks are compiled out of normal builds.

After TestFlight distribution, optional device testing can cover microphone permission, Bluetooth routing, speech model installation and retry in airplane mode. Interrupt recording by locking the phone. Check the recovered audio after reopening. Verify Files import from your preferred provider, landscape rotation, text entry and sharing to your Mac.


## Production tasks and delivery

Open the episode to see saved feedback and tap the **Sync** arrows in the upper right to check delivery. Files can confirm a write to a local provider. **Sent to Google Drive** requires confirmation from Drive. **Received by production** means the receiver acknowledged this event. Further reviews can still be open.

During a private first listen, **Note at this moment** pauses the mix and saves a note at the current frame. Resume to finish playback. **Save & close** keeps the draft on that device. Submit the questionnaire once to send the notes with that recording's review.

For a rights hold, compare the remaining direction count with the open permissions. **Review next permission** opens the evidence and available choices. Save source choices, then submit them together. Recording a documented private use needs an enrolled producer, a matched source and explicit terms. Production must validate the register before any recording or publication decision.

[Ideas and the share extension](../docs/production/ideas.md) describes local storage, the exchange format and both targets' signing configuration.
