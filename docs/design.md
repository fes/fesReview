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

## Connected review architecture · 0.7

The desktop reviewer above and the connected review desk have separate lifecycles. The Mac receiver is a Python process. It can exchange work while the desktop player is closed. There is no hosted application database. A selected private library, device storage and a studio's local records have different responsibilities.

```text
studio adapter -> studio/review.py -> private exchange -> folder_sync.py -> selected folder
                       ^                      |                                |
                       |                  receipts                        file provider
                  local inbox                 |                                |
                       ^                      v                                v
                signed return slots <- private transport <-> DeskDrive / Files on device
                                                                   |
                                                       ProductionStore + local media
                                                                   |
                                                  DeskHome -> DeskReview -> editor
```

### Ownership and lifecycle

| Boundary | Durable state and responsibilities | Recovery |
|---|---|---|
| Producer adapter | Selects cleared copies, assignments and eligible roles. Owns native decisions, evidence, side effects and any eventual publication. | Reconcile against the producer's records before repeating an action. |
| Python bridge | `studio/review.py` validates a versioned manifest, immutable media and events. `studio/folder_sync.py` exchanges snapshots, verifies signed envelopes and maintains device history. `studio/drive.py` provides a separate optional Drive transport. | Retain conflicting files for inspection. Publish complete assets before referencing them. |
| Selected folder | Replicates the library index, media, receipt files and device return slots. File provider visibility can lag a successful local write. | Refresh after reconnect. A partial download cannot replace a verified library. |
| iPhone and iPad | `ProductionStore.swift` owns library selection, the local index and event files. `DeskDrive.swift` handles authorized Drive transfers. Files bookmarks offer a second connection path. `BackgroundTransfer.swift` supports transfers subject to OS scheduling. | Reopen the same library. Retry existing events with their original IDs and bytes. Keep pending work through loss of connectivity. |
| Review and editing | `DeskHome` shows assignments, history and service observations. `DeskReview` binds forms, notes, voice candidates and drafts to the selected item. `TimelinePlayer`, `ProjectView` and `CastingView` edit private copies. | Restore the last saved revision. A changed edition needs a fresh applicability check. |
| Other intake | The share extension hands off local copies through the app group. IdeaInbox and IdeaStore manage separate request and response packages. | Preserve originals and verify package identities. Neither path grants production authority. |

### Requesting a remote copy

The app assumes the reviewer is away from the production computer. It needs no location permission. DeskHome describes the current assignment and DeskReview keeps local paths inside **Mac options**. ProductionStore binds a signed Auto-Send note to the current library, item, revision and assignment token through `remoteReviewV1`. A saved event suppresses duplicate taps and survives offline use. The transport receipt covers the event bytes. It cannot unlock playback.

The receiver checks the waiting editor assignment, active signer, audio role and current inputs before queuing a private request. The published assignment can report `remoteRequested: true` while awaiting clearance. A separate authorized `mobile` offer replaces that state and enables the existing verified player. Changing the inputs invalidates the old token. For a website, preserve these transitions and the exact-revision checks on the server. Return a request ID for idempotent retries, expose scoped status, and authorize each media fetch independently. Keep private filesystem paths and dispatch packages off the web.

### From a local edit to an application receipt

1. Open a validated item by library, item and revision. Preserve the project, shot, take, note, source hash and exact time anchor. Presentation labels and playback positions can change independently.
2. Back and Discard close without submission. Save persists a revision. The connected submission control exports the committed timeline, separately saved notes, referenced attachments and any saved ballot through `ProjectFeedback.swift`. The ZIP omits the source movies. Check library membership again after export. Storage failure leaves the project available for retry.
3. Persist a local event before reporting success. Attachments use content digests. Sync can upload the same bytes more than once. A successful send still needs a matching receiver receipt. The bridge validates the return and ingests it into a private inbox. The studio verifies device, role, edition and decision scope independently.
4. The optional `acknowledgments` map in `production.json` binds event ID to the SHA-256 of the exact event file. The optional `applications` map uses the same key and digest. Each entry has exactly `sha256` and `state`. The allowed states are `pending`, `applied`, `held`, `superseded` and `rejected`. Unknown or mismatched results fail validation. An absent result leaves transport history intact. Older adapters may never report application.
5. Applied means the producer recorded that event for its revision. Remaining checks, spending, eligibility for public use and final viewing are separate. Files and account access alone cannot establish signer authority.

### Dedicated web client planning

Keep the existing file formats as compatibility fixtures. Start with a read-only, authenticated mirror of cleared manifest fields. Limit every item, thumbnail, media range and history request by library membership and current role. Serve immutable media by digest with range support. Preserve frame indexes, rational times, timebases, caption offsets and original bytes through any proxy conversion. A browser preview needs an explicit mapping back to the original.

Introduce an outbox only after offline browser storage, quota loss, device revocation and signer enrollment have safe behavior. Use an immutable event ID and byte digest as the idempotency key. Reject the same ID with different content. Store blobs before acknowledging an event. Project receiver status separately from producer application. Bind all actions to a specific revision, expose superseded drafts and keep an export path. The local adapter remains the sole production writer during migration. Avoid two active consumers for the same order.

Run synthetic parity tests with both clients. Include disconnect after commit, two devices, expired credentials, edited receipts, partial ZIPs, microphone interruption, provider lag and stale media. Compare event bytes and visible state after relaunch. Switch one library at a time and retain the file bridge for rollback. Hosting, identity provider, retention, regional storage, browser signing and media delivery remain design decisions. See [operator setup](production/SETUP.md), [context coverage](production/context-review.md) and [acceptance](acceptance.md).

The current application summary is an assertion by the selected library. Its hash detects event substitution. Anyone with write access to the manifest could misreport a state. Only the private producer record can resolve a dispute. A website must authenticate its response channel, isolate writer permissions and preserve an independently auditable receipt before presenting that stronger assurance.

### Playback feedback and delivery recovery

DeskReview opens the chosen recording or the shared episode player for a mix. Both use the existing verified audio cache. A performance note uses the normal voice recorder, local immutable outbox, signed device batch and exact-byte receipt. The anchor binds the offer token to a cue or mix time and one of four actions. A script request blocks new orders locally before sync. Production verifies the signer and current offer, persists the request and applies the episode revision hold before examining new authorizations. The receiver returns the hold independently of the transport receipt. Playback can save a position. It never certifies a listener.

An optional owner confirmation uses a separate key issued by the receiver for one private destination, exact assignment and audio digest. A signed request, a signed clearance and a verified mobile copy are three different states. The client displays clearance, transfer or repair until the mobile offer appears. For a website, keep those states and event IDs on the server, require role checks again at delivery, and enforce the script hold in the order transaction. The browser may cache notes but must not be the authority on spending or listener independence.

### Locked-screen review audio

The iOS app declares background audio alongside background fetch. These are independent. Fetch and Drive permissions do not control listening. Starting playback of verified local review audio activates the playback audio session. The episode waveform, timed replays and editor marks share one AVPlayer in DeskStage. Take comparisons use AVAudioPlayer in DeskAudition. Each binds ReviewTransport for Play, Pause and Toggle only while the player is open. Now Playing receives the generic title **Private review**, elapsed time, duration and rate. The app supplies no identifying metadata or remote seek, skip or decision commands.

A scene transition checkpoints listener progress without pausing audio. The draft keeps complete file protection. While protected storage is locked the in-memory checkpoint stays live and is saved on unlock or activation. Termination during a lock can lose progress since the last protected write. The listener can open questions at any position. Take advancement follows successful playback completion, the existing consecutive-play setting and the current queue. An interruption or removed output pauses playback for explicit resume. Closing the player removes command targets and releases its audio session. Recording, video and synchronized projection stay foreground activities.

For a web port, test the Media Session API and browser background restrictions on each device. Keep listening progress separate from signed decisions. Never infer playback completion from elapsed wall time, a hidden tab or a lock event. Preserve generic metadata, interruption behavior and protected draft storage.


### Background transfers and recovery

All Drive file traffic goes through DriveTransfers and one persistent background URLSession. This includes discovery, paginated listings, version checks, first connection, the index, review files, attachments, receipts, signed returns and legacy exchange uploads. Only OAuth uses the ephemeral client. Credential exchange gets finite execution time and never stages a refresh token in an upload file. User interaction for sign-in and file selection requires the foreground.

| Operation | On interruption or relaunch |
|---|---|
| Lookup or version check | Reissue a fresh lookup. Never use an orphaned metadata response to authorize a write. |
| Download | Reattach to an outstanding task or recover a quarantined copy. Explicit requests use a marker bound to the task number and a key derived from library, URL and checksum. Check the latest listing, byte count and digest again before installing. |
| Signed return | Download and verify the current packet, merge authorized feedback, recheck device and version, then upload from a file with If-Match. Preserve the outbox until the corresponding receipts arrive. |
| Legacy return | Create a resumable session from file-backed metadata, validate the session endpoint and upload each immutable attachment before its event. Relist before retry. Compare digests and reject collisions. |
| Local package or provider | Keep the app eligible for finite background execution during preparation, import, copy and verification. Files and share extensions control their own lifecycle. Retry from the working review after a provider interruption. |

An explicit transfer can run when periodic refresh is disabled. The scheduling flag follows the task through asynchronous calls. Disabling scheduled work cancels those tasks without dropping requested files. Stop Auto-Send invalidates the current send and cancels upload tasks. Disconnect cancels both directions and clears matching staging files. If iOS expires a refresh, outstanding background tasks may finish. Independently of transport success, only receiver evidence confirms receipt. Force quitting can stop transfers until the next launch.

For a web client, keep checksums, conditional writes, authorization, outbox and receipt reconciliation independent of the browser’s background capabilities. Persist pending operations and support explicit resume after the tab closes.

### Episode downloads and background refresh

A connected library with no saved preference starts with Background Sync enabled. Read an existing value before applying the default, including false. The selected library, device state and connection still gate periodic refresh. Existing manual and signed return channels keep their separate authorization. iOS determines periodic scheduling.

DeskAudioRoom starts one EpisodeOpening attempt for a verified cache hit, a Files import or a direct Drive request. DriveLibrary filters the parent folder by the exact assignment filename. It checks identity, location, uniqueness, size and checksum. DriveTransfers uses a user-initiated background URLSession download for the selected episode, independent of scheduled sync. A per-request marker scopes a late completion to a library, endpoint and digest. Disconnect removes the markers and cancels the library transfers. A quarantined result must pass the current listing and byte verification before installation. A verified WAV moves directly from private staging into the digest cache. Take archives undergo additional per-entry checks.

The download delegate reports byte counts against Drive metadata. An independent UI timer exits a stalled attempt after 45 active seconds without progress. Each callback must match the active attempt. Close, cancellation, switching import source and retry retire earlier callbacks. Files coordination can outlive cancellation, so check cancellation again before installing bytes. The download never completes a listener draft or sends a decision. For a web client, preserve these states and recovery choices and test the browser's actual transfer lifetime separately.

### Episode notes, attestation and a web client

One Listen action opens DeskAudioRoom. The room owns the episode player across scrolling, background transitions and questions. DeskStageView presents the waveform, scrubber and 15-second jumps. A seek preserves paused or playing state within the track, clamps at either end and updates the saved position in both directions. ListenDraft binds local answers, notes and position to item, revision, offer token, audio digest, frame rate, duration and questions. Existing anonymous responses and held attempts keep separate keys. Start with blank notes at zero. Offer protected drafts by date. An optional local UUID separates subsequent writers and their listener details while keeping older filenames readable. No local draft identifier goes to the receiver. Neither checkbox state nor a claim of independence comes from the playhead.

| User action | Transport and retention | Effect |
| --- | --- | --- |
| Save notes or Save first listen | The signed note contains the visible text and an anchor with listenNoteV1 (offer token), mix (digest) and firstTime (independent-first-listen or no). The receiver checks the current assignment, signer, role and receipt. | A report can be saved without answers. The story review stays open. |
| Flag this moment | performanceV1 references a cue or a mix offset with an optional voice attachment. | An explicit request for script changes can put recording orders on hold. |
| Save story review | audioV1 carries a response whose sole field $confirmation encodes answers and explicit listener fields together. Validate the listener, current round, digest, timed evidence and repairs. | The production system evaluates the actual response. The receipt alone never clears the review. |
| Confirm a prior anonymous response | listenerV1 retains the original event binding or a distinct fresh attempt. | The original answers remain immutable. |

For a website, serve one authorized media stream with byte range support. Keep the player mounted while the note form changes. Use the same edition identifiers for local draft recovery and idempotent submissions. Keep the authenticated sender separate from the listener’s account. Recheck access on every write. Retain the private receiver as the authority on the current round and any change of status. A seek, a completed byte transfer and a playback event carry no decision.

### Current cut, timing and receipt projection

The direction and cut share a result via productionWork.preview and boardReview. Validate the parent, episode, revision and sole movie. Match local root decisions on this movie and author. Merge identical choices, show conflicting choices for reconciliation and distinguish pending delivery from signed production confirmation. A new edition starts without a vote. Scene grouping is a private deterministic operation. The optional sceneCount never implies animation approval. Old open scene keys cannot trigger a new preparation. A fresh escalation key remains separate.

A failed mix can carry overrunCue, affectedLines and timingCheck (verify, picture, dialogue or inspect). No raw log crosses this boundary. A raised timestamp denotes a request for attention. Compute lateness from due. A future web client should use the same validated summary, show the current result before actions and keep notes available during handoff.

A visible poll with scheduled refresh off follows the foreground scene lifetime. Explicit tasks retain their independent lifetime. For legacy immutable returns, reserve a Drive ID once per library, folder and filename and persist the content digest before POST. Every retry uses that same ID. A conflict or uncertain PUT leaves the return queued until a fresh listing confirms the digest. This protects a late background completion even when a concurrent listing was stale.

### Recording search and picture readiness

A current mobile assignment or script hold supersedes an archive ticket. Render one handoff in the episode and use the same result on Home. The optional unmatched count complements found on completed archive and casting checks. Older results without totals stay readable. Use explicit zero as an empty search. Distinguish a missing voice, partial inventory and full candidate set. Keep the signed productionWorkV1 follow-up separate from generationV1 cost approval.

For a passed storyboard the optional motion counts belong to its exact preview and verified shot count. Show only aggregate readiness. The operator keeps the detailed scene breakdown. A completed scene plan still needs an actionable next step. A new ticket key invalidates obsolete commands when prerequisites change.

### Producer decisions

An optional producerStages map on the private index assigns an active stage ID to opaque device IDs. These assignments require pairing, enabled owner membership and producer and audio access. They apply only to the exact direction card. Evidence checks retain the research role. The receiver authenticates each return independently and checks current authority before applying an edit. Existing clients without this routing support may show Access needed.

A whole-stage pass sends only the confirmed mode, pass and standard text. Reading position is incidental. Stage feedback needs a written or dictated explanation and holds the check. Attach voice or passage annotations separately. An upload receipt confirms transport only.

### Production ownership and history

A follow-up deadline measures production response time. A current reviewer control stays available after that deadline. A saved request stays in the outbox until the receiver replaces its key or refuses the return. Inspecting, claiming and escalating a production task never confer approval. The list shows a storyboard result and the current task together. The episode shows the outstanding prerequisite and the production history. Optional openedAt, requestedAt and acceptedAt are bounded Unix seconds for the current ticket. A pending escalation uses raised. A receiver keeps an unstarted copy or mix request open past its deadline. Overdue alone never establishes authority to run a failed or already completed operation. New scope retires the old acknowledgment. No operator identity or private log is exported.

### Production recovery

In Connection, an enabled paired owner on a processing device can request a single local status refresh. The receiver advertises a one-use key and the previous attempt. The signed deskRecoveryV1 note rides an existing library item solely for transport. The receiver checks the receipt, current owner, membership, age and key, consumes the key before work and publishes the result with a new key. The pending view offers sync and an operator fallback. Successful status checks can coexist with creative holds. Older libraries omit the capability. Recovery never requests AI, generation, approvals, role changes or clearance.

### Episode navigation

My Work ranks each episode once by the most relevant current work. Browse groups the same destinations by production. A scope uses the distinct show, season and episode fields inside the current library. Missing episode IDs form shared collections at the matching production, season or library level. Route strings occupy a separate namespace from manifest item IDs. The app resolves the current catalog when displaying the episode. No download is needed to open that screen.

Notes stays a cross-production inbox. Its links carry the episode and selected event. Opening the original item preserves the revision and uses the normal transfer and authorization checks. The episode joins current reviews, production work, received or pending submissions, assets, notes and previous reviews. Selecting an item is the only step that opens its review or downloads its media. Older decisions cannot authorize new revisions. Searches are independent across Browse and Notes.

### After a storyboard pass

A shot review is a separate decision. The receiver can link the current assignment through shotCard while shotStage is review. Show its local save and receipt while awaiting the result. Omit the earlier production deadline and repeat preparation control. The references, changes and verify stages belong to production. They identify the next task explicitly, independent of animation prompt counts. A follow-up is a message to the production queue. It grants no generation or spending authority.

A private listening request can require a second, owner-only decision. A valid deliveryKey places that approval in My Work for the eligible owner. A matching local approval displays as sent while the receiver checks it. A missing key, transfer or repair state cannot authorize delivery.

### Production plans

The studio can link a waiting episode to one current stage decision through dispatchCard. Its dispatchStage identifies the question as references or editorial. The manifest checks the episode, revision, permission list, role of the form and uniqueness of the link. The library, episode and detail views use the same decision. A saved response takes precedence over a cached form. Only the studio can publish the outcome. Briefs, revision work, returned feedback, verification and missing access are separate production states.

The studio publishes the effective follow-up deadline as due. Ignore that compatibility date while a decision belongs to the reviewer. A planning pass permits private preparation only. Keep source files, AI review records, authority checks and editing on the production host.
