# Operator setup

Begin with the [environment graph and gates](IMPLEMENT.md). Use a separate private directory per studio. Exchange only the items needed by each reviewer. Keep secrets in a dedicated account and store logs privately. A local directory works without any service. Do not share a production root, private mapping file or signing material.

## Run a private trial

Use a clean copy on a Mac with Python 3.11 or later. Run these commands at the source root before building. Use a fresh trial directory outside the source tree. The local tools use the standard library.

```sh
umask 077
python3 -B scripts/check-boundary.py
python3 -B -m unittest discover -s studio
trial="$HOME/ReviewTrial"
python3 -B studio/review.py demo "$trial"
python3 -B studio/review.py check "$trial/Exchange"
python3 -B studio/review.py receive "$trial/Exchange" "$trial/Inbox" --watch
```

1. Keep the receiver running. It checks returns, copies attachments, updates the private `Inbox/example/index.html` and `queue.json`, and returns receipts. Stop with Control-C. Omit `--watch` to run once. Nothing installs a service.
2. [Install the iOS app](../../ios/README.md). Place **only Exchange** in a location writable by the reviewer and receiver. If you move the folder, restart the receiver with its new path. A directory on a Mac is visible on a phone only through a shared provider or an explicit copy. For manual transfers bring the new event and attachment files back before running the receiver and take receipts back to the device. Never replace the working directory with a stale copy.
3. Choose **Connection → Advanced → Connect writable folder** and select the folder containing `production.json`. Find the first reading. Use **Keep offline** for items needed on a trip. Open them, disconnect the network, add a note to L1, quit and reopen. Reconnect and use **Sync**. A pending note stays on the device until the receiver confirms it. Allow the foreground app to sync. Never assume background processing or a Files icon proves delivery.
4. Inspect the inbox and copy the returned note ID. In a second terminal set `trial` as above and replace EVENT with the ID. Send a correction using the second reading already in the demo.

```sh
python3 -B studio/review.py respond "$trial/Exchange" EVENT words-2 ready "Check the new wording" editor
```

5. Sync again. Compare the changed passage with its original. Record verification or explain what still needs work. Check the returned thread. A receipt proves ingestion only. A device author string is a label. Confirm the reviewer and their authority separately before accepting a decision. Keep competing decisions for resolution.

## Prepare your own requests

Use one publisher per exchange. Keep one exchange per authorized audience. A reviewer with folder access can read its entire history. Use separate libraries for blind and directed readers, with neutral titles, prompts and filenames. The combined demo is a software test. Never put answers, internal links, real identities or private context in a blind request.

### Context for every human request

The owner requires enough context to decide from the request itself. Apply this to every human decision, including requests opened from a waiting task, a shared review, an older exchange, a budget or access control, or a recovery screen.

- Identify the affected work and current revision. For episode decisions include show, season and episode where applicable. Name every affected member of a shared request. Use neutral identifiers and only the permitted material for blind reviews.
- State the question, why a person is needed, what each choice changes and what remains restricted. For spending, show the estimate, unit, existing allowance and requested increase. For recovery, show the failed step and the effect of the proposed action.
- Include the actual material or evidence needed to decide. Put text on the card or attach a directly openable, revision-bound copy. A filename, a status or directions to another screen cannot substitute for the material.

Check the attachment at publication and again when opening or sending a decision. If a required item is missing, corrupt, withdrawn or from another revision, show what is missing and make production responsible for repair. Offer a download retry when a current copy is available. Preserve drafts, pending responses and receipts. Keep unrelated reviews and sync usable. Restore the action only after checking the current material, assignment and permissions. A receipt alone never authorizes an action.

### Prepare the exchange

Make a private UTF-8 specification like `example.json`. This example assumes an approved image under the specification directory.

```json
{
  "id": "trial-library",
  "title": "Studio review",
  "items": [
    {"id": "coat-1", "subject": "coat", "revision": 1, "kind": "asset",
     "title": "Coat silhouette", "show": "Sample", "season": "1", "episode": "02",
     "details": "Check the outline at thumbnail size.",
     "media": [{"label": "Front", "path": "prepared/front.png"}]},
    {"id": "wardrobe-1", "kind": "catalog", "title": "Wardrobe",
     "show": "Sample", "refs": ["coat-1"],
     "media": [{"label": "Overview", "path": "prepared/front.png"}]}
  ]
}
```

```sh
python3 -B studio/review.py publish "$exchange" "$spec"
python3 -B studio/review.py check "$exchange"
python3 -B studio/review.py receive "$exchange" "$inbox" --watch
```

Set all three paths outside the checkout. Keep the specification, credentials and inbox outside the exchange. Prepare only approved derivatives, strip identifying metadata, and inspect nested packages before placing them beneath the specification. Publishing copies media by digest, then replaces the index. A new edition needs a new item ID, the same subject, and an increased revision. Saving notes never increments that revision. Link earlier item IDs with `refs`. Reuse block IDs across edits and issue fresh IDs for new lines. Avoid inferring matches by filename or time alone.

| Kind | Input and review scope |
|---|---|
| `story`, `direction` | Ordered `blocks` of `id` and `text`, optional `questions` in the same shape. Use only text and neutral prompts for blind reading. Directorial context goes in a different packet. |
| `asset`, `catalog` | Named PNG or JPEG views for character poses, props and collections. Add searchable labels and references. Inspect at scale, compare and mark up. |
| `model`, `simulation` | One USDZ or GLB. GLB preview supports uncompressed triangle geometry and transforms with simplified materials. Supply a separate rendered view for appearance or unsupported features. A simulation can instead be a prepared MOV or MP4. Keep editable sources private. |
| `audio`, `casting` | One or two WAV or M4A files, or a single prepared casting ZIP. Character-only ballots need no media inside the ZIP. [Compare descriptions and return notes](../../ios/README.md#compare-written-characters). Use the [voice selector](../../ios/README.md#playback-controls) to audition samples. Episode ballots require a full listen for each choice. The alias on a button never replaces the assigned sample code in a return. |
| `scene`, `cut` | MOV or MP4 views or one self-contained timeline ZIP. Finish the embedded review to return the feedback package. Keep originals available. |
| `projection` | Two prealigned movies, background and hologram. Check isolated layers, timing, blend and loop transition, then verify the actual display, surface, alignment, brightness and audio on site. |

## Mac control with a synchronized review folder

Use one exchange per authorized audience. Give libraries unique IDs and descriptive names so two devices can cache several without mixing notes. Do not connect a raw production directory. A cloud account or someone with access to the shared directory can read its entire history. Confirm the account and inherited permissions first. Keep confidential sources and any feedback that cannot leave the device out of this workflow. Permission for AI review is separate from permission to put material in cloud storage.

| Location | Contents |
| --- | --- |
| Mac private storage | Originals, local exchange, independent review evidence, private inbox, approvals, credentials and backups |
| Synchronized folder | Published index, referenced review copies, device notes and attachments, verified receipts and explicitly sent editor replies |
| Phone or tablet | Cached index, downloaded items and durable pending notes |

For Google Drive for desktop, use an existing private parent directory in the approved account. Start with a new synthetic trial. Use a fresh directory for each argument below. Keep the private side outside all synchronized locations. Use absolute physical paths. The receiver has no OAuth credentials and never changes sharing.

```sh
umask 077
python3 -B studio/review.py demo "$trial"
exchange="$trial/Exchange"
inbox="$trial/Inbox"
shared="$approved_parent/Review trial"
python3 -B studio/folder_sync.py publish "$exchange" "$shared" "$inbox"
python3 -B studio/folder_sync.py watch "$exchange" "$shared" "$inbox"
```

**Publish** copies only media named by the validated index and writes the index last. Publish new approved revisions explicitly. Upload order can differ from local write order. Check the provider's sync indicator and verify from another device before departing. A local write cannot establish provider delivery.

**Watch** polls every 45 seconds while running. It receives complete feedback, verifies each revision and attachment, and returns a receipt for the exact event. It never publishes new Mac revisions or drafts. Use `receive` for a single pass. Inspect the private `Inbox/<library-id>/index.html`, `queue.json` and `Inbox/sync-status.json`. The last file records a completed local check, including counts for the entire shared history. A missing or old timestamp means the receiver needs attention. If the Mac is asleep or the process is stopped, the reviewer can continue with downloaded items. Confirmation waits for the Mac and the next device sync. For unattended use, run the watcher in the same logged-in user session as the provider. Use a user login job with absolute paths and a private log, after testing folder access from that job. Do not run two receivers on a library.

For a Mac that receives reviews unattended, stop the foreground watcher and generate a private job file after the first successful round trip. Use a stable installed copy of the tools. The command below only prepares a file. The job runs `receive` at login and every minute while the Mac is awake and the user is logged in. It cannot publish new requests. The file contains local paths. Keep it outside shared storage.

```sh
python3 -B studio/folder_sync.py agent "$exchange" "$shared" "$inbox" > "$trial/receiver.plist"
plutil -lint "$trial/receiver.plist"
```

After authorization, install the file under the user's LaunchAgents directory using its unique label and load it with `launchctl bootstrap` in the graphical user domain. Verify an actual return and check the private sync timestamp. To stop the service use `launchctl bootout` in that domain and move the job file out of LaunchAgents. Keep all exchange and inbox files.

macOS can permit an interactive app to access a provider while denying the same script launched at login. Check the job's last exit code and confirm that the private timestamp advances. If access fails, unload the job and run `watch` in an authorized interactive session. Leave that session open and restart it after logout. Avoid granting broad disk access to a script interpreter.

On **each device**, enable Drive in Files. Choose **Connect review folder** and select the folder containing `production.json`. For an existing library tap the status next to Sync, then **Connect review folder**. This saves a read grant for the index and media and keeps the device’s existing feedback file and pairing. If Files disables folder selection, choose **Open production.json** at setup or **Open library** from the menu. Reopening the index explicitly replaces the read folder connection. [Enable Auto-Send](#auto-send-with-an-individual-file) with this device’s own feedback file. Verify a test note and receipt from each device. **Connect writable folder** is a separate exchange method for libraries using direct folder writes.

To send a specific producer reply, use the existing local `respond` command and explicitly select the returned ID. Have the recipient sync again.

```sh
reply=$(python3 -B studio/review.py respond "$exchange" "$event" "$item" ready "$message" editor)
python3 -B studio/folder_sync.py reply "$exchange" "$shared" "$inbox" --event "$reply"
```

A receipt means the receiver accepted the feedback. Only an authorized studio decision can change a cut or approve a release. Incomplete files and conflicting event IDs remain unresolved. Keep both copies for reconciliation, restore the original by digest and retry. Never roll an index back or replace a published item in place. A withdrawal concerns workflow status and does not remotely erase a cached copy. Use the provider's access controls when a device is lost.

## Google Drive for an existing review library

Use this connection when the Mac exchanges private files through Drive for desktop and iOS Files will not grant folder access. Keep the existing receiver, library ID, signed device return files and Mac receipt process. No desktop OAuth secret or public sharing link is needed.

1. In the authorized Google Cloud project, enable the Google Drive API. Check Google Auth Platform branding, audience and data access with the administrator. Keep the trial private and add the authorized test account if required. Register an **iOS** OAuth client for the exact signed bundle identifier from the app's build settings. A Play upload service account cannot sign in on a user's behalf.
2. Configure the signed iOS build outside Git. Set `REVIEW_DRIVE_CLIENT` to the public iOS client ID and `REVIEW_DRIVE_SCHEME` to the reversed client ID from Google. The installed URL scheme must match. Do not put a client secret, user token, folder ID or real configuration in the repository. Check the built app’s Info.plist for both expanded settings. The default build explains missing configuration and keeps Files available.
3. Choose **Connection → Connect Google Drive**. Read-only access uses `drive.readonly` to find pre-existing libraries and fetch their contents. Existing Files Auto-Send can continue. To update a device return file without Files, explicitly enable **Send feedback directly through Drive** before signing in. This requests `drive`. Both scopes are restricted, account-wide Google grants. The application limits discovery to production indexes and their parent names, reads review content from the selected folder, and limits native writes to the selected device return file. Use a dedicated review account where possible. Check Google verification requirements before offering a wider distribution.
4. Select the library by parent name, date and folder ID suffix. For direct sending choose the return file provisioned for this device, then confirm. The app checks library, slot, signing key and revision history. It does not create a new device slot. A fresh device still requires pairing. To change accounts use **Reconnect Google Drive**. **Switch back to Files** forgets this local Google credential. If you started on Drive, select the original index and feedback file in Files to restore that transport. Revoke Google access in the account to withdraw the grant itself.
5. Start with a synthetic library. Check download and offline reopening of an asset, take package and listening copy. Send one note per device. Confirm the Mac receives each once and the index returns the exact event hashes. Verify that another device’s file is rejected, an interrupted write leaves the event pending, and a changed revision or revoked grant cannot trigger a write. Test real sign-in and conditional uploads on an authorized device before relying on them. A successful HTTP request is not a production decision.

The client stores the refresh token in this device’s Keychain, uses a system sign-in session with PKCE and refreshes while the app is active. Direct downloads use Drive v3 metadata and checksums. Signed replies use the Drive v2 file resource’s ETag for a conditional update. A mismatch stops the write. The immutable local queue remains until the Mac acknowledges it.

## Optional app-created Drive exchange

Try the folder workflow first. Some Files providers do not grant directory access. The optional connector needs a private Google Cloud project with the Drive API enabled, a desktop OAuth client and a separate iOS client registered for your signed bundle ID. Use the same project and authorized account in a private trial. The connector uses `drive.file` with a folder it creates. It does not crawl existing folders.

```sh
python3 -m venv "$HOME/.review-tools"
"$HOME/.review-tools/bin/python" -m pip install google-auth-oauthlib google-api-python-client
"$HOME/.review-tools/bin/python" -B studio/drive.py "$exchange" "$inbox" "$desktop_client" "$state" --watch
```

Use a private desktop client JSON path and a new private state directory per library, both outside shared storage. Restrict permissions to the operator. This process runs the receiver as well. Complete sign-in and read the folder ID from `binding.json` in that directory. Keep tokens, IDs, OAuth configuration and private logs out of source, tickets and examples.

Choose the intended single owner at first sign-in. The first sync creates a private folder and binds it to the library and Drive account. Omit `--watch` for one sync. With `--watch` the connector repeats every 45 seconds. For an existing exchange use `--check` instead to verify the signed-in owner, folder and visible exchange files without transferring content or changing the binding. Sign-in may refresh local credentials. A legacy binding acquires the verified owner on the next normal sync, retaining its folder and queued work.

The connector checks private ownership at each listing and before uploading. It also rechecks the existing index before overwriting it. If access fails, keep the state directory and local queue, check the original account and folder permissions with the operator, then run `--check` before resuming. The connector never adjusts sharing. These checks cannot prevent a sharing change during an upload. Use a dedicated private account and keep the folder private throughout.

For a separately configured iOS build set `REVIEW_DRIVE_CLIENT` to the public iOS client ID and `REVIEW_DRIVE_SCHEME` to its dot-separated components in reverse order using an external Xcode configuration or command-line settings. Never embed the desktop secret. Use **Connection → Advanced → App-created Drive exchange**, enter the authorized folder ID and sign in. This legacy exchange sends separate event files. Use the existing-library flow above for signed device slots. Test access revocation, interruption during attachment upload, retry and receipts from a second device before relying on it. Keep the connector running for automatic returns. No ticket tracker or public service receives feedback.

## Recovery and release

Keep a private backup of the exchange, receiver inbox and local unsent work. If a transfer stops, retain the connected device and restore the original binding. Check provider access, free space, file completeness and the expected revision. Run `check` and the receiver, then sync. Do not delete local data to clear a pending counter. Quarantine conflicting or damaged copies, restore verified objects from backup and preserve both histories. Revoke lost credentials with the provider. Roll back using the previous app and a separate verified snapshot after preserving pending feedback.

Follow [the implementation gates](IMPLEMENT.md). Run `bash scripts/smoke-desk.sh DEVICE_UDID` on a booted simulator. Inspect the explicit `source-files.txt` inventory and supply a private, nonempty file of literal identifiers, one per line, outside the tree. Run `python3 -B scripts/export-clean.py "$output_zip" --deny "$markers"` with a fresh external path. Review the resulting ZIP and build it in isolation. This scan supplements manual inspection of assets, dependencies, rights, logs and binary contents. Never redistribute a working checkout or its history.

Run `python3 -B scripts/gate-report.py "$candidate" "$evidence"` with a private JSON object keyed by gate name. Each row has `candidate`, `result`, `tests`, `reviewer` and an `artifacts` object mapping paths relative to the evidence directory to SHA-256 hex digests. Only record `passed` after the gate's stated checks. Changed or missing evidence, gaps and blocked parents prevent a green release. A passing report does not authorize publication.

## AI review permissions

Open **Productions → Browse** on iPhone or iPad. Search by asset or by **Local only**, **Remote cleared** or **Unclassified**. Open a version to see its permission. Choose **Propose a change**, select a different level and explain the reason. The proposal goes through the ordinary note outbox. The producer verifies the person, evidence and original revision outside the app. A note cannot grant permission. A later producer snapshot shows the accepted state. A fixed restriction cannot be relaxed here.

A studio may add the following optional field to a nonblind item in a private specification.

```json
"reviewAccess": {
  "asset": "asset-v1",
  "access": "unclassified",
  "previous": "state-v1",
  "fixed": false
}
```

Use stable identifiers for the asset version and its current permission decision. Supported levels are `unclassified`, `local-only` and `remote-cleared`. Only local-only items can be fixed. Older items have no recorded permission. They convey no authority to send data. Keep blind spoken readings free of this metadata.

For an administrator library, use a separate exchange and the `classification` kind with a title, identity, revision and reviewAccess. Omit media, blocks, questions and references. Only updated clients understand this kind. Use a new revision and ID after a decision. Never put private file paths, license text, credentials or approval evidence in the exchange.

A proposed change is a note with `proposedAccess`, `accessAsset` and `accessPrevious` in its anchor. Its text explains the reason. The producer must check for superseded versions or competing notes before recording a change. This field describes AI review permission only. It does not control exchange access or grant rights to publish, generate media or monetize.

## A private desk for one reviewer

Open Productions at launch. Files returns to standalone projects. Use the library connection agreed with the publisher. Use **My Work** for requests, follow-ups and saved decisions. Use **Browse** to find material by production or episode, including previous reviews. Choose a production for its current material or filter by All, Assigned to me, Current, Waiting or History. Search includes passages and feedback summaries. **Notes** groups feedback by production and episode, with the most recent activity first. Search by episode, title or feedback text.

My Work shows a single summary for each episode with outstanding work, ordered by status. Browse shows the library by production and keeps shared collections separate. Select an episode in either tab to find its reviews, production steps, submissions, assets, notes and previous reviews. Browse matches appear first. Select a note in Notes to open the episode with that note at the top. Choose **Open original item** to return to its exact revision. Use Back to return to your list. Connection includes service activity and timestamps.

Tap a section heading to collapse or expand its rows. This device remembers each section separately in each library. Counts stay visible when a section is collapsed. Use separate libraries for distinct audiences.

**Current voice auditions** identifies the round accepting decisions and its linked role comparisons. Older linked rounds and matching legacy A/B guides move into **Show archived**. Use **Listen to earlier audition** for playback. This does not reopen voting or change saved responses. Unlinked character briefs stay in the library.

Use the archive box beside an episode item or swipe left to put it away on this device. Open **Show archived** at the top of the episode to see the items and restore one with **Unarchive**. The switch appears when there are hidden items. Open requests, production recovery and notes remain available. A new revision is visible by default. Hiding a copy never sends feedback, changes the shared library or cancels production.

To move whole sections, select **My Work**, **Browse** or **Notes**, then **… → Reorder Categories**. Drag the handles and tap **Done**, or **Cancel** to discard the draft. Each tab keeps its own order for this library on this device. Searches leave hidden categories in their saved positions. New categories appear at the end of a custom order. **Restore Default Order → Done** resets the current tab and keeps collapsed sections closed.

Archived forms stay in Previous reviews. Open the current request in My Work, even if the title and revision are unchanged. Previous forms retain their notes and queued feedback. They no longer accept new decisions.

To control assignments, supply the complete optional top-level `work` list with every publish. Each entry contains an existing `item` ID, a short `label` and a `state` of `action`, `waiting`, `library` or `history`. Only current editions can be active. An empty list clears assignments. Omitted items remain in history. Libraries that never supplied a list retain legacy pending behavior. A local decision removes that item from this device's work list. The producer controls the next assignment and all formal decisions.

If Files only offers individual files, use **Open library** and choose `production.json`. Sync rereads that file when the provider permits. Reopen the latest index if its bookmark stops resolving. Select the matching media by the displayed filename prefix when prompted. If Auto-Send is unavailable, use **Export feedback** to save pending event files and attachments into the same private folder. The receiver can summarize verified receipts in an optional `acknowledgments` object mapping event IDs to exact SHA-256 digests. A matching receipt confirms delivery. Before using Connect writable folder, preserve pending feedback and disconnect the file connection.

### Listening to scripts

In **My Work**, open the studio reader comparison for your language. Play a sample fully to enable its switch. Choose three different readers and use **Confirm three readers** then **Send round**. For another comparison choose **Recast**. The voices you chose become the initial shortlist. You can refine it and request enough new voices to make three to six options. A private listening selection leaves the episode cast unchanged.

On a prepared owner script tap **Listen**. Tap the reader name above the text to switch at the same line. Tap a line to play from there. **Include scene descriptions** starts off and is available only with a prepared second track. **Add note** opens the original line for feedback. Download each reader while connected for offline playback. Missing readings leave the text available. Listening never completes an independent read-aloud.

The optional studio comparison uses a single library checkpoint with the readers header, three to six blind samples and a signed readerRound answer. A library audio companion references the exact direction script by ID and revision. Its first block identifies scriptReadV1 and the reader label. Later blocks pair original line IDs with spoken and expanded start times in milliseconds. A spoken time of -1 marks an optional description. Keep listening material out of blind libraries.

### Short decisions

Submit once. The app returns to the list after saving your decision on this device. The episode shows the decision under Submissions, where you can check delivery. In index-only mode, use **Export feedback**, then sync after the receiver processes the files. A receipt confirms delivery only. To clarify a saved decision, open it in Browse and add a note. A new assignment has its own decision.

A publisher may opt an item into a short form by setting `decisionMode` to
`draft-v1` or `stage-v1` and supplying a nonempty `questions` list. Use a fresh
item ID and edition. These entries describe the scope of one personal review.
Omit the mode for individual written answers, blind readings and specialist
forms. Classification items and blind stories cannot use short forms.
Upgrade the receiver and devices together before publishing short forms.
Old clients cannot submit a valid scope confirmation.

Choose **Decide** and confirm that you personally reviewed the listed points.
Approval needs no typing. Notes, changes and holds require a short typed or
dictated explanation. Draft forms also offer **Check in draft** beside a
passage or in the menu. This allows the next draft while reserving a creative
question for playback. Use a hold for safety, factual, rights or other blocking
issues. A recording can accompany the text. Receipts confirm delivery only.

The decision anchor carries `reviewed` equal to the mode and a `decision` of
`pass`, `notes`, `check` (draft only), `rework` or `uncertain`. For every choice
except plain approval, `note` must match the event text. A plain approval omits
`note` and uses exactly `Approve for draft` or `Approve this stage` for its mode. Preserve the exact
`block` and `quote` together when selected. The producer checks the current
assignment, reviewer identity and scope before recording any decision.

### Background Sync

Background Sync starts on for connected libraries. Upgrading keeps an existing off setting. Tap the connection status above **My Work** to change it for this library on this device. Only the selected library gets periodic checks. iOS chooses when to run them. The app uses the same access and sending settings as a manual sync. An index with manual export stays manual. A writable exchange can send pending events. Disconnecting turns background sync off for that library.

You can lock the screen or switch apps after starting a Drive transfer. Library updates, recordings, storyboards, other media, attachments, receipts, pairing and feedback files all use the iOS background transfer service. Turning off **Background Sync** stops scheduled refreshes. You can still complete transfers you start. To stop authorized feedback delivery, use **Stop Auto-Send**. Disconnecting cancels transfers for the library. Neither action recalls data already delivered.

Sign in and choose a destination on screen. Files, share sheets and other apps control the transfers they receive. iOS may pause work or end the time available for local preparation. After a force quit or interruption, reopen fesReview and tap **Sync**, or reopen the item. A fresh listing and integrity check are required before reusing downloaded data. Check for the matching receipt before removing pending copies.

### Auto-Send with an individual file

When Files can edit a document but does not grant a writable folder, keep the existing index connection. The operator can provision a separate return file for each device in the same private folder after publishing the index. Use a new device label for a replacement device. The receiver requires the system OpenSSL tool and the existing private inbox.

```sh
python3 -B studio/folder_sync.py provision "$exchange" "$shared" "$inbox" --device tablet
python3 -B studio/folder_sync.py watch "$exchange" "$shared" "$inbox"
```

In My Work, tap the status beside Sync, choose **Enable Auto-Send** and select **tablet-feedback.json** in that library. This authorizes sending existing pending feedback and new feedback from this device. Use a separate file on a phone. The device stores its signing key in the Keychain. It writes the signed batch on connection, after saving and during sync, including background checks if enabled. Let Files finish uploading. A local write does not confirm delivery. Large batches over 32 MB or 512 events require manual export. If the provider cannot edit in place or refresh a bookmark, reconnect, use Export feedback, or preserve pending feedback and disconnect before using Connect writable folder. Stop Auto-Send in Connection to stop future writes. Retain the original library and pending files.

The receiver checks the device signature, library, slot, attachment hashes, event bytes and assignment before issuing receipts. The studio publisher should refresh index acknowledgments for file-only clients. Signed evidence and public device fingerprints stay in the private inbox. For workflows that require verified identity, independently compare the displayed pairing ID with the operator. A file or a device label alone does not authorize production. Use the studio workflow to revoke a pairing.

### Foreground checks and waiting items

An open index checks on activation and after a save. With no feedback pending, repeated unchanged checks gradually slow from 45 seconds to five minutes. A pending upload, pairing or receipt retains the short interval. Manual Sync checks immediately, including the linked feedback document. A byte-identical index already validated in this session can reuse its parsed contents. The app still checks for new receipts and retries pending sends.

Waiting items display the producer’s current explanation inside the item. They stay out of Continue reviewing and the approval queue. Leave a Note for the production team when useful. Notes carry no decision authority.

### Device pairing and production follow-up

A receiver may list trusted administrators in `pairingAdmins` using the same identifiers as `processingDevices`. Only the operator establishes the first trusted device. On another device connect a separate return file, tap Connection and copy the pairing ID directly to the administrator. Confirm it in Connection on the trusted device. Verify the ID in person or over an independent trusted channel. The app signs a ten-minute request in the existing feedback batch. A compatible receiver must validate both bindings, the administrator, time and request ID before responding in `pairingResults`. Sync the new device and check for Paired. A pairing request never belongs to a script or becomes a review decision.

A compatible publisher may include `followUps`, mapping waiting item IDs to lowercase 64-character hex identifiers for current blockers. **Move up queue** asks for an earlier turn for eligible work. **Flag for production** raises a blocker on the operator’s list. Both send a signed note with the identifier in `priorityV1`. Check the refreshed assignment for confirmation. Receipts only establish delivery. No playback, spending, dispatch to another person or gate approval is implied.

### Production activity

In **Next step**, the icon and bold heading identify the state of the work. The text below gives the details. For example, **Production is checking results** means production owns the check. **Open production details** shows its report. **Ready for review** means a reviewer can act.

In Connection, tap a production activity count to see the matching items in Browse. Open one for the last report and next step. Queued work is scheduled for automatic processing. In progress means the receiver observed its worker start. Checking results means the worker exited and the outcome needs reconciliation. The app combines the service report with the current assignment. Ready to review is an available task. Needs a listener and Needs a researcher identify independent work. Access needed leads to connection help. Awaiting update keeps a submitted request visible. With production covers a handoff to the Mac. Blocked means a failed check or an unresolved production issue, including missing rights evidence. A successful diagnostic can leave a blocker open. A saved choice or a received submission never counts as approval. A flag does not launch a job. Use Sync to refresh the latest published state.

Publish an optional `activity` map keyed by current waiting item ID. Each value has `state` (one of `queued`, `running`, `checking`, `stalled`), `since` (first observation) and `checked` (snapshot time), both in integer Unix seconds. Keep the explanation in the assignment label. Omit entries without evidence. Those display as Waiting on production. Running reports expire after five minutes and queued or checking reports after ten. Expired entries display Update overdue until refreshed. A missing update cannot prove a failure or authorize a retry. Activity never changes the review assignment, decision or revision.

### Checking production from a paired device

A **Service report** is the last published snapshot. **Worker last seen** is the most recent observation of an automatic worker. It can predate the snapshot. Neither time certifies progress on a particular episode. The device checks more frequently while the current report shows an active worker. It can age out without any network access.

Open a stalled assignment. **View flagged claims** links to passages in the current reading copy. Use the preparation or diagnostics button to request a check from the production computer. Sync for the outcome. If work remains blocked, follow the stated handoff. **Copy handoff for operator** copies the episode reference and next step locally for ten minutes. Paste it into a trusted production session. Pending decisions remain under Submitted until the assignment changes.

Publishers can add integer Unix times in `reported` and `workerSeen`. A `steps` entry belongs only to a stalled direction item. Its `kind` is `research`, `listen`, `recordings` or `inspect`. A research entry can map claim IDs such as `C001` to existing block IDs in `claims`. Never publish hidden instructions, full reports or unselected sources. Include an optional 64-character lowercase hex `key` for a signed note with the sole anchor `recheckV1`. Bind it to the current blocker, deduplicate requests, replace the key with each result, and report `checked` and `ok` together. Success means the check ran and prepared the requested handoff. The production authority still decides whether a gate passed.

### Picture dispatch

Open a waiting episode with **Ready for dispatch**. A paired owner with production and audio access can choose **Dispatch**. The Mac prepares a local storyboard cut and shot list. This never authorizes purchases, sharing, animation approval or release. Sync to check acceptance and completion. If preparation fails, check the inputs on the Mac before **Retry dispatch**. For a missing receipt, send details from that device.

The optional `pictureDispatch` map carries only the exact waiting direction item’s key, state and shot count. Sign one note with the sole anchor `pictureDispatchV1` and that key. The operator must verify the current assignment, role and signed receipt before dispatch. Retire the key after a failure or a changed edition.

### Production tasks

Open **My Work → Episode** and choose a first listen or recording comparison. If no mobile copy is available, tap **Request remote review**. Pair Auto-Send first if prompted. Keep the app open to send, then tap the **Sync** arrows in the upper right. The app distinguishes a local save, transport delivery and production acceptance. **Remote review requested** means production still needs to clear a private copy. Once the offer arrives, open the player or review takes here. If a request stays pending, check the connection and ask the operator about clearance. A changed assignment needs a new request.

**Mac options** contains local preparation and Finder instructions. Only a ready local assignment includes a path. On the production Mac open the displayed path with Finder’s Go to Folder. A fresh listener uses only the player, listens once in full and completes the form that appears after playback. Give the downloaded review to production for validation. No invitations are sent. Recording comparison leaves selections, paid generation and approval with production. Private audio stays on the Mac.

The optional assignment inside a stalled step contains a version-bound token, state and numbered timing information. A paired device sends an ordinary signed note with one anchor set to that token. Use `assignmentV1` for local preparation or `remoteReviewV1` to ask for an in-app copy. A compatible receiver verifies the signed receipt and current permission, then queues the request and publishes `remoteRequested: true` only on a ready assignment without a mobile offer. Remove that field when attaching the separately authorized offer. Update the receiver and publisher together before enabling the new client. Only the current receiver can issue the package. Older clients can continue reading the waiting item.

### Review audio on a paired device

When a publisher explicitly enables mobile review for an edition, open **My Work → Episode** and select the episode. The app opens verified cached audio first. On a cache miss it reads the named file through the existing connection when Files permits. If Files grants access only to the index, choose **Connect review folder**. Select the folder that holds the index and media. If the provider cannot grant a folder, choose **Import all review audio** and pick the publisher’s **Review Audio.zip**. Keep it zipped. You can also send a copy of **Review Audio.zip** from Drive to fesReview using the share sheet when the app is offered. Open the intended library first. Files delivers a copy. The app verifies and stores matching takes and listening copies for current assignments, ignoring unrelated entries. Temporary imports are never saved as connections. New or replaced recordings may need a new import. If Drive cannot deliver a copy, save the ZIP locally in Files and import that copy. Use **Import just this episode** for a single take package or listening WAV. An assignment with no available takes needs no file.

- **Review takes** lets you hear a recording before choosing it, request a replacement or request all missing readings. You can resume saved choices on this device. Enter a reason and submit the complete set once.
- Open **Listen** for the current mix. With a compatible assignment, choose five answers on one screen. Feedback and **Note at this moment** are optional. Choose a consistent private reviewer ID or enter your existing one. Only confirm if you independently heard the whole episode for the first time without a briefing or a production role. Tap **Submit review** once. If you already heard that exact mix, you can finish without replaying it.
- **Production tools → Send notes only** leaves the review open. **Use detailed review** offers a longer account. Earlier assignments still use **Answer story questions** and **Save story review**. **Save first listen** on those assignments only reports listening.
- Start blank on shared devices. **Resume my saved notes** opens your own draft by date. Confirmation resets on reopening. Return the device before opening editorial feedback.
- Leave Auto-Send connected and Sync for the production result. A receipt confirms delivery only. A request for recordings does not spend credits.

The optional assignment field `mobile` identifies the exact media and questions for one edition. A signed note carries its token in `audioV1` and a JSON string in `response`. The receiving studio must validate the signer, current assignment, evidence and response before applying it. Share only material explicitly cleared for this exchange.


### Narration authorization

A producer can issue a bounded estimate on a recording assignment. Review the listed lines and provider. **Authorize generation** asks for confirmation of one batch. Optionally enter an episode total including earlier commitments. Only future eligible batches within that limit and cast can proceed without another confirmation. The limit governs estimated credits. Provider charges can differ. Eligibility, actual production checks and balances remain with the receiver. An authorization can wait for provider setup. A rights request never authorizes spending. Keep credentials exclusively on the production computer.

The optional `generation` field identifies the exact offer, new and preserved line numbers, estimated credits, prior commitments, episode limit and status. The device signs a `generationV1` note with the estimate, scope and limit. Never treat an ordinary note, recording selection, request for rights review or receipt as spending authority.


## Production rights checklist

For matched sources needing a decision, **Submit private approval** immediately queues just the selected edits and starts sync. **Never** adds no producer deadline. Any earlier source limits still apply. Turn on **Set expiration date** to add a cutoff. Use detailed terms for a documented renewal. It skips saved drafts. Confirm the territory and conditions before submitting. Production verifies producer access for this edition. A receipt only confirms delivery. If the report stays unchanged, ask the operator to check your device’s access.

Use **Save choice** for each source, or **Select sources** to apply a common evidence reference or replacement search. **Submit all** queues the saved choices as one signed response and starts sync. Each affected source shows its status. You can draft additional choices while production processes the report. Recheck stale drafts before sending them. An older receiver needs the batch and anonymous listening update before enabling this workflow.

Open the episode and select a source under **Choose what to do**. **Production checks** keeps existing evidence, recorded instructions and pending verification available. Compare the source name, origin, description, affected shots, evidence and remaining checks. **Verify automatically** asks the receiver to compare enrolled files and refresh the production report. Keep private documents, signed URLs and credentials out of feedback. Use **Resolve a group** only for references or replacement searches.

A statement of ownership or permission needs explicit confirmation for one use. **Use with attribution (corner credit)** prepares a timed credit for a permitted use. Confirm rights, complete attribution, required links and placement before compositing. A credit grants no license. Choose a search, removal plan or original replacement brief to change course. When a specific replacement quote exists the device can record a maximum budget. This never starts a job. The Mac returns results on sync. The actual production register and independent job checks govern the next stage. Older checklists support references and replacement requests.

## Faster recording review

In **Review takes**, enable **Play consecutive takes** and play the first line of a run. A thin outline encloses each group that can play together. Playback follows the numbered cues through changes of speaker and stops at an existing choice or missing take. You can request a new reading on an individual line. When playback ends, tap **Accept all** at the bottom to save the fully heard, undecided takes in this group. A single confirmation lists any cues with technical or timing warnings. Include them in the decision or accept only takes without warnings. Earlier choices and requests for new readings stay unchanged. Use **Undo group** to reverse the most recent group, or show all rows to change individual decisions. Choices stay local until you submit.

When every cue has a choice, **Ready to submit** replaces the audition prompt. **Review and submit choices** remains visible even with **Show remaining only** enabled. Check the counts and any optional note, then tap **Submit choices**. No reason is required. A receipt confirms delivery. Production verifies the selected recordings before the episode can advance.

**Play next after choosing** starts the next undecided available take after an individual decision or group acceptance. It skips unavailable audio. Both settings are saved independently for all episodes on this device and survive closing and reopening the app. An independent first listen remains separate.

### Owner controls and recovery

Open **… → Users & Permissions** from the production library on a receiver-enrolled owner device. Choose a device and a show or episode. An episode setting takes precedence over a show setting. Inherit removes the selected override. A cap constrains future recording orders across the episode. It never authorizes a purchase. Check Recent changes after syncing. Drive file sharing is managed separately.

A rate-limited order lists saved and missing readings. Retry sends a request for the missing readings only. If the receiver cannot reconcile provider history, leave generation on hold. When all receipts exist, Resume audio checks uses the local recordings.

In a source checklist, select one source or choose **Select all**. Approve use only after verifying evidence for every included source under the same terms. Save drafts, review the list and choose **Submit all**. This requests production and private screening coverage only. A credit or shared evidence reference is a separate instruction.

For a completed anonymous listen, give the original device to the independent listener to confirm their answers, add a listener ID and identify a timed example. If independence cannot be confirmed, start with a new listener. Earlier private answers stay separate. Research checks are grouped under each episode. Open next check leads to the outstanding form.

### Editorial playback and remote delivery

If a listening copy is missing, choose **Request remote review** and sync. A compatible library can offer **Approve private copy** to an authorized owner. Check the episode, revision and audience before confirming. The receiver verifies the exact mix and delivers it to the existing private library. Other requests can still need production clearance. If you see a repair notice, ask production to check the delivery. Sync again after the repair. For a new individual WAV absent from an older ZIP, use **Import just this episode**.

Open **Listen**, scrub to a line and choose **Production tools → Flag this moment**. For individual recordings, tap **Flag** during playback or **Flag cue** on a line. Pick **Keep performance**, **Request new reading**, **Return to script** or **Request editing change**. Add text or tap **Record voice**, then **Stop recording** and **Send feedback**. Playback pauses to record the note. Saved notes appear with delivery status. Keep production tools closed during an independent listen.

A script request disables new recording orders on this device. Sync and check for production confirmation before assuming the receiver has stopped new work. An existing order may finish. Other notes are direction for the editor. The recording ballot, creative approval and spending permissions remain separate.

### Listen with the screen locked

Start playing an episode or a take in fesReview, then lock the device or switch apps. Use **Play** or **Pause** under **Private review** on the Lock Screen or in Control Center. You can also use headset controls. **Play consecutive takes** keeps the current run going across available takes. A call or disconnecting headphones pauses playback. Check the output and press Play to resume.

Return to the app to flag a moment or answer questions. Locking never submits feedback. Story questions are available throughout playback. Leave the app open until you unlock to save the latest progress. Closing the player ends the controls. The Background Sync switch only affects synchronization.


### If episode audio takes time to open

**Listen** checks saved audio first. On a direct Google Drive connection the player finds just the requested episode, shows downloaded megabytes and a percentage, then verifies the file. You can switch apps or lock the screen during the download. Leave the player open. **Close** and **Cancel download** stop the attempt. If there is no progress for 45 seconds of active use, choose **Retry Google Drive** or **Choose review audio**. In Files, select the matching WAV or take package. You can also import **Review Audio.zip**. The file name beside the import button identifies this edition. Files providers control their own delivery and may supply no byte count.

Finishing a download does not count as listening. Return to the player to start. Background Sync never sets up Auto-Send or changes who can review a library.


## Short episode review protocol

Set `episodeReview` to `episode-v1` on a ready listening assignment with an active mobile copy when its receiver supports this response. Older clients can still send the detailed review. The existing signed `audioV1` response contains one `$episodeV1` string encoding the mix digest and review. Check the exact offer, digest, unique reviewer, full first playback and independent attestation. Validate all five choices and optional notes. The receiver determines the result. Concerns go to the editor. A receipt alone only establishes delivery.

### Editor sound notes

For an episode awaiting editorial follow-up, open **Review sound notes**. Play each excerpt, then choose **Keep as is** or **Request changes**. Add feedback if helpful and tap **Submit sound review** once. The app saves a draft on this device. Sync for delivery status. These choices guide the editor and leave the original listening verdict, spending and release decisions unchanged.

Publish one immutable audio item as action work. Its only reference is the matching waiting direction item with an inspect step. Supply 1–12 distinct WAV clips and one ordered block per clip. The first block ID is `soundNotesV1`. Use the label for the time and subject and the block for the question. Change the item ID when the mix, clip, prompt or assignment changes. The paired audio reviewer returns a note anchored to this item ID under `soundNotesV1`. Its JSON response contains picks keyed by exact media filename (keep or change) and a note. Verify the signed event, permission, receipt and current edition before recording any choices. Retire the action on completion or replacement. Keep earlier returns for reconciliation.

## Production handoffs and storyboard playback

The optional productionWork map describes a pending direction item. Its kind, state and due time tell the reviewer what remains. A key offers a single productionWorkV1 request. The receiver must check the device, current edition, task and permission again at execution. A claimed job can become overdue. A repeated refresh or receipt cannot resolve it. A confirmed rejection makes an expired recovery request available again.

A completed storyboard may reference a library cut by preview ID. The cut must point back to this direction and match its show, season, episode and revision. Open storyboard checks the local file before using the connected Drive library or Files folder. Direct Drive transfers use background downloads, byte progress, hash verification and an idle timeout. Timed feedback stays on the cut. Granting a private copy makes it available to everyone with access to that library. No grant covers another version, spending or public release.

A storyboard decision appears on the cut and its episode. A saved decision still needs delivery. **Storyboard passed** confirms production received a pass on this exact movie. Reopening it allows notes without another vote. A hold, change request or conflict needs production attention. Scene planning is automatic on supported receivers. A scene count means the plan is ready. Animation and motion review remain separate.

A failed mix may show the first affected cue, total affected lines and the next check. Production inspects the private timing plan. An escalation goes to the lead immediately. Only the follow-up deadline makes the update overdue. Sync to see progress.

### Recording and picture follow-up

A recording search lists the matches and remaining lines together. With no matches, request an estimate. With some matches, request verification and an estimate for the rest. With all matches, request take review. Resolve uncast roles first. A search and a follow-up request spend no credits. An available estimate or playable offer replaces the search. Check the listed lines before authorizing any recording order.

After a storyboard pass, open **Shot readiness** for scene briefs, approved references, animation instructions and selected clips. The next request depends on what is missing. A private planning request cannot place an animation order or approve the resulting film. A submitted request is visible until production acknowledges it or a follow-up is due.

### Returning from a shot or audio request

Open My Work and select the episode. Choose **Review shot instructions** once. Sync to see the confirmed result. A pass moves the work to reference preparation. Feedback returns the instructions to production for changes. Animation prompts and selected clips are separate measures. A deadline on the new task belongs to production.

After requesting a private listen, sync again. If **Approve private copy** appears, an eligible owner can confirm this specific mix for everyone with access to the private library. This is a separate decision from requesting a copy. Once sent, sync for the offer. If access is missing, ask the owner to check the episode permissions.

### Review a production plan

Sync and open the episode from My Work. Open **Review reference plan** to check the coverage of proposed storyboard sources, or **Review script repair plan** to see what the editor needs to revisit. Pass to request the described private planning work or send a concern. Neither choice approves artwork, a script, a recording order or spending. After saving, sync for the verified result. A saved response and a production result are separate. A role restriction needs an authorized producer on a paired device.

The studio accepts only a single linked producer form for the same episode and revision. Keep the prior snapshot on a partial refresh. Reopening a plan after saving must show the pending return. A changed plan requires its own decision.

### Checking progress after a decision

Open the episode. **Last reported step** describes the task at the last sync.
The step follow-up date applies to production tasks. A reviewer has no automatic deadline. A production follow-up can
also be due for the episode as a whole. A saved decision remains on this
device. A receipt confirms delivery. A storyboard pass requires the
receiver's decision on this edition of this cut. A pass does not certify
the next production task. Sync to see a later result without voting again.

The optional executionV1 map is read-only. Each key identifies a waiting
direction item. Each entry carries its revision, phase, a short next step
and Unix seconds for since and due. Include the concrete dependency and
responsible party in the next step. My Work, Browse and the episode show
this report after a checkpoint closes or production takes over a recording
or casting search. Use the operator phase for a production dependency.
When no worker is assigned, start the operator text with `Unassigned - `. For a production repair use `Production blocked - `. Keep the prefix and specific next action within the 150-byte printable ASCII limit. The app marks these handoffs as **Production needs repair**. Use queued or running only for a confirmed queue entry or pickup. Reserve verification for an actual check. Omit the map on older exchanges.
Managed libraries must refresh through their receiver, which stages the
new index and restores verified results before replacing the old index.

### Choose a previous illustration

Open **Review artwork** and find the shot. On an open redraw, expand **Previous versions** beneath the latest image. Compare the original or a numbered redraw with the latest. Choose the version to use, or choose **Request redraw**. Browsing leaves your saved choice alone. Use **Undo** to clear it.

**Review and send** includes available choices across scenes. Check the totals, then choose **Send artwork choices**. Missing images stay saved for a retry. Sync for confirmation. A conflicting choice needs production review. The selection covers the reference image only. Generation and spending require separate permission. Earlier versions appear when the production desk supplies a verified history for that shot.

## Owner production report

On the direct Google Drive connection, the [Production screen](../../ios/README.md#check-production-across-episodes) reads an optional `production-system.json` beside `production.json`. Publish only in a library whose entire audience can read these details. The app limits the display to a paired, enabled owner administrator. Anyone with Drive folder access can still inspect the file. Exclude private source paths, credentials and unapproved identities.

```json
{
  "library": "trial-library",
  "productionSystemV1": {
    "checked": 1800000000,
    "mode": "active",
    "returns": {"prior": 2, "unverified": 1, "held": 0},
    "lanes": [
      {"name": "Mix", "tasks": [
        {"state": "queued", "count": 2, "title": "Dialogue edits", "next": "Pick up the oldest edit."}
      ]},
      {"name": "Picture", "tasks": []}
    ]
  }
}
```

The heading summarizes activity at the report time. Only a running assignment confirms pickup. Queued work awaits pickup. For waiting assignments, name the dependency and who can resolve it. Put the last finished step in the title and the next owner and action in the next field. Completed groups appear in History. Several assignments can refer to one episode. When all reported steps are complete, open Browse for the current episode status.

On active reports, use the optional `returns` object for saved responses. Include all three counts, each from zero to 1,000,000. Count earlier editions under `prior`, applications awaiting confirmation under `unverified` and holds under `held`. Exclude these records from lanes and assignment totals. Older reports can include checks on saved responses in their lanes. A previous report cannot confirm current activity. Refresh to check for updates.

Use the exact library ID and the actual observation time in Unix seconds. Publish one complete file on state changes and check periodically for missed updates. Keep the same file when a check fails, so its original timestamp remains visible. A successful check may report `paused` or `degraded` with an empty lanes array. Only `active` reports describe work areas and saved responses.

Use up to 64 unique work area names, each with up to 256 assignment groups. An empty task list means idle. Each group has a state of `running`, `queued`, `waiting`, `repair`, `review` or `complete` and a positive assignment count up to 1,000,000. Reserve running for confirmed starts. Use single-line plain text up to 80 characters for name, 160 for title and 360 for next. Keep the entire report at or below 128 KiB. The app checks the current index checksum and the report checksum before showing updates. When the index changes, **Sync library and refresh** updates the index, rechecks owner access and retrieves the report without sending feedback. A normal library sync still uses the configured feedback connection.


### Shared review links

A waiting episode can link to a review card by item ID in `reviewTargetsV1`. For a shared exception or casting review, set a direct link from the primary episode at the same revision. Map each companion episode ID to the same card ID in `groupedReviewTargetsV1`. All episodes must share a show and season. Companion episodes can have different revision numbers. A current companion can still reach its assigned card after the primary episode advances. Remove companion links when a card retires. The app ignores unresolved companion links. Links provide navigation only. The card assignment and device permissions still govern submission. For an exception, state the proposal and scope explicitly. All outcomes require a note. The app displays production instructions verbatim and keeps them separate from the three fixed choices. Only the selected code determines the outcome. Publisher wording cannot extend permissions.

### Refresh and episode changes

Pull down at the top of My Work, Browse or Notes to run the same sync as the toolbar. This respects the existing feedback settings. Pulling down in Production status checks the report only.

Open an episode and expand **Episode progress**. The arrows show a typical order. Several phases can run together. “Not reported” means there is no current evidence. “Voices selected” describes casting only. The last phase concerns private handoff.

Paired owners with the required roles can use **Request changes** at any stage of a current episode. Select or enter character names one per line, describe a script edit, or identify one scene by name, number or timecode. Save and check delivery in Notes. The request preserves the current version. It grants no permission to order, record, spend or publish.

The studio inbox records this as ordinary `reopen` feedback. A current matching leaf has a `changeRequest` in `queue.json`. Check the sender, edition, exact role or scene and existing permissions before starting a revision. A recheck requires reconciliation. Never treat the inbox as an execution queue or a receipt as a completed revision.

Publishers can optionally include `episodePhasesV1` keyed by current direction item ID. Each entry has a decimal string `revision` and any verified `script`, `audio`, `scenes` or `review` states from `complete`, `decision`, `ready`, `blocked` and `waiting`. Casting accepts `selected` or `waiting`. Storyboard assembly uses existing dispatch evidence. Omit unknown phases.
