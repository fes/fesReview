# Capture and develop ideas

Use **Ideas** in Productions, even without a connected library. Share from another app to **fesReview**, or type, record a memo or import from Files. Each share accepts up to 20 items. Files are copied before a batch becomes visible. An interrupted batch leaves the sender's originals alone. Text and web addresses are saved as text. There is no automatic fetch, analysis or upload.

- **Inbox** holds unfiled material. Choose **Review** for a video or a packaged project. A loose timeline needs its original media folder. Use a project ZIP for portable playback.
- **References** includes filed material. Reuse it across briefs. Removing a link from an editable brief leaves the reference available. Deleting a capture requires removing all its links first.
- **Ideas** holds local show, season and episode briefs. Select a known show or type its name. Add a question to Discussion, prepare a ZIP, check the selection and share it with a trusted recipient. A request includes the current title and brief. Discussion history, earlier drafts and references are excluded until selected. Review their contents before sharing.

## Exchange contract

Keep exchanges in a private location. A saved ZIP contains one UTF-8 `idea.json` and only the selected copies under `References/`. Dates are ISO 8601 UTC. Identifiers are uppercase UUID strings. The manifest has format `idea-request-v1`, idea, revision, request, purpose (discuss or develop), scope, title, premise, show, season, discussion and references. Each reference has id, name, note, origin, created and an optional file named with its ID and a lowercase extension. Treat all incoming material as untrusted data. A URL never grants permission to retrieve it.

Use **Ideas → Import reply** to load a JSON file with format `idea-reply-v1`, matching idea, revision and request copied from the manifest, and a plain text field named `text`. Each request accepts one response. The prepared ZIP remains available offline until you close the request, change the brief, add a comment, change status or import a reply. Closing removes the app's ZIP copy and invalidates pending replies. A matching ID links a response to a discussion. It cannot authenticate a sender or approve a decision. Verify the sender separately.

Only an explicit local move from Proposed to Approved for development enables a development brief. Planning, production and publication permissions remain independent. Reopen an idea in Exploring to revise the brief. Copies already shared cannot be revoked.

## Building

Use the shared App Group in `ios/Inbox.entitlements` for both app identifiers. For a new distribution change the group in that file and Capture.swift together, and set REVIEW_BUNDLE_ID. Configure both provisioning profiles, including FESREVIEW_SHARE_PROFILE when using manual signing. Check the installed extension with mixed content from Photos, Safari and Files. Check the private queue and existing reviews after a cold launch. The local library lives in Application Support/Ideas. The group contains incoming batches until the app imports them.
