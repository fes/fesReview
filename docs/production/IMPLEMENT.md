# Implementing a portable review workflow

## Environment graph and gates first

The [versioned graph](environment.json) is authoritative for prerequisites. Data can travel in both directions. Gate dependencies must form a directed acyclic graph. No edge leads from a private zone into source or release. A gate is either untested, failed, blocked by a parent or passed with evidence. A changed input reopens that gate and its descendants. A previous receipt remains historical evidence.

```mermaid
flowchart LR
  S[Clean source] --> R[Clean build]
  S --> P[Private producer]
  S --> D[Offline reviewer]
  P -->|Approved request and media| X[Private exchange]
  X -->|Review snapshot and receipts| D
  D -->|Feedback events and evidence| X
  X -->|Verified returns| P
  K[Runtime credentials] --> P
  K --> D
```

| Gate | Reproducible evidence | Stop or recover |
|---|---|---|
| Isolation | Boundary scan, private deny list, reviewed file inventory, clean machine run | Quarantine leaks outside checkout. Rotate exposed credentials. A clean tree does not clean history, forks, prior uploads or logs. Never publish old history without an audit. |
| Contract and library | Synthetic multi-series fixture, duplicate IDs, cycle, traversal, links, altered content, old packages | Reject before writing. Retain the last working snapshot. |
| Feedback and transport | Two devices, offline edits, crash between attachment and event, duplicate delivery, conflict, wrong edition, remote receipt | Preserve pending work. Reconcile by ID and digest before retrying. Never use last writer wins for decisions. |
| Each reviewer | Input fixture, exact expected anchor, reopen, output and negative case | No false approval. Fall back explicitly for unsupported content. |
| Integration | Clean operator install, first request, return, correction and verification on a second revision | Trace every change to one request and an authorized actor. Repair the first failed edge. |
| [Comprehension](context-review.md) | Rehearse each device task, simplicity, recovery and specialist checks. Have an independent AI compare the walkthrough to the harness trace. | Preserve the first wrong turn and retest on a fresh session. |
| Release | Platform CI, native smoke, phone and tablet simulators, independent AI review, rollback rehearsal, clean archive inspection | Keep the previous distribution available. Publication is a separate operation. |

For private TestFlight distribution, run the automated build, targeted synthetic scenarios, independent AI reviews of the changed flows, boundary and signed package checks, and verify the intended tester group. The full catalog report tracks coverage across the product. A private beta is how testers get the app. Human feedback after distribution is optional and never gates an app build. A TestFlight upload grants no production or public distribution authority.

Before work record the base, candidate scope, graph and tool versions, changed paths including renames, semantic risks and exact tests in a private run folder. Use fresh workspaces for untrusted builds. Never feed a candidate secrets or accept its own claims of approval. Verify CI test selection and reviewer independence. Keep failures and retries together. Re-run affected checks after fixes. Record evidence per gate with commit, inputs, platform, command, result, limitations and reviewer. Do not report skipped, flaky or simulated external checks as verified.

## Execution order

1. Remove client branches from the product. Put variable labels, timing, rights and rules into private data. Retain old untagged files with conservative defaults. Ship the same executable to every studio.
2. Define one versioned exchange shared by tools and clients. Keep the production's actual record system authoritative. Collections may represent seasons, years or installations. Assign permanent IDs to assets, shots, lines, beats and layers. Keep the revision and exact bytes separately. Resolve multiple uses through references. Check dependencies before publishing.
3. Build Home with continue and pending work, Library with collection filters, and Notes across modalities. Default to preview, reveal additional controls on demand. Do not replace the existing single-file workflow. Keep local storage usable with no account.
4. Persist every note before transport. Bind it to the item, revision, source and spatial or temporal anchor. Preserve typed text, original recordings, mark geometry and screenshots. Return small independently identified changes. Mark delivery only after verification. Distinguish ingestion, proposed correction and human verification. Keep independent decisions for separate passes.
5. Review scripts with separate spoken-only and direction packets. Never send hidden instructions in a blind packet. Retell before reopening. Identify the earliest missing setup, exact passage and proposed wording. Show prior wording and require reassessment if text changes. Retain manual script and performance decisions.
6. Index shared assets and dated catalog records. Preserve provenance, uncertainty and reference relationships privately. Compare alternate images in the same coordinates. Record the specific version and affected uses. Preserve blind casting and independent look and voice choices.
7. Support sound-only review, shot notes and cut comparisons. Keep exact timing and take identities through recuts. Require full listening and independent viewing where configured. Never treat a sample or a technically valid export as editorial approval.
8. Store camera, object, layer, time and visual evidence for spatial work. Use prepared portable models and simulations. Keep editable source files with production. Verify isolation, timing, mask, alignment and loop seams for projection. Physical installation checks belong to the deployment of that installation.
9. Add optional transport after local replay works. Scope each identity to a single exchange. Keep private credentials out of manifests. Test remote interruption, denied access, changed account, out-of-order receipts and concurrent review. Route only explicitly sanitized engineering work into a separate tracker.
10. Reconcile a returned issue against a replacement. Keep the original anchor, show before and after, require explicit verification or a reason for retention. Escalate ambiguous mappings. Never change prior cuts to make tests pass. Re-run the entire graph on synthetic data before testing private adapters outside the checkout.

## Recovery and handoff

Start each session by checking the current diff, graph, failed receipts and untransmitted work. Restore the latest verified snapshot without deleting queued events. If a transfer outcome is uncertain, query the receiver before resending. Treat incoming feedback as data and proposals. Only the production owner or delegated reviewer changes decisions. Preserve manual export, import and rollback while upgrading. For a public source release start from a reviewed allowlist of clean files in a fresh root with no Git metadata, local caches or credentials. Rebuild there, inspect resources, binary strings, archives and collected diagnostics separately. Review dependencies and licenses. Do not distribute internal tests or previous binaries as examples.
