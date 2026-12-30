# Can a new reviewer finish the task?

Run this loop for every changed capability and revisit the existing catalog on every release candidate. The unit of review is a goal on a specific device at a specific stage. A correct outcome can be a deliberate stop with work preserved and a named next owner. Saving, sending, receipt and authorization each require separate evidence.

```mermaid
flowchart TD
  C[Changed application or task] --> I[CI compares inventory and builds cases]
  I --> R[Harness proves the task and setback]
  R --> O[AI first impression]
  R --> S[AI simplicity and verbosity]
  R --> D[AI consequence]
  R --> B[AI recovery]
  R --> A[AI accessibility]
  R --> E[AI expert path]
  R --> T[AI conditional checks for authority, cost or isolation]
  O & S & D & B & A & E & T --> J{All applicable checks pass?}
  J -->|Yes| V[Independent AI checks result against runtime trace]
  V -->|Pass| G[Automated release checks]
  G -->|Authorized private beta| TFB[TestFlight]
  TFB -. optional .-> U[User feedback on installed build]
  R -->|Fail| F[Keep trace and fix first cause]
  J -->|No| F
  V -->|Fail| F
  F --> C
```

The executable graph is in [context_review.py](../../scripts/context_review.py). Failures loop through a new run. Dependencies within one run remain acyclic. Use the focus command with the same base and candidate as plan for a development checklist. It narrows a small allowlist of isolated changes and always includes contract, feedback, transport and sensitive access, spend and isolation tasks. Unknown or shared changes use the full matrix. A candidate change invalidates release evidence conservatively. A changed passing observation invalidates its descendants. Integration must pass before the aggregate comprehension gate can pass.

## Private beta and feedback

Run the affected cases on synthetic inputs before distributing a private TestFlight build. Use simulator traces, application tests and independent AI sessions. See [the release sequence](IMPLEMENT.md) for package checks. The full-catalog report measures all cases separately. Record physical device observations after testers have the build. Human testing is optional, has no entry in the gate evidence and cannot block app distribution. Reproduce reported problems with synthetic inputs and add regression tests. Production permissions, independent listener requirements and actual editorial decisions remain unchanged.

## Adding a feature or changing language

1. Add or revise a row in [journeys.tsv](journeys.tsv). The separator is a vertical bar. Give each distinct goal a stable ID, functional gate, source and literal anchor, risk, starting state, neutral goal, success oracle, setback and safe recovery. Include entry from a deep link or resumed task if the result differs. Keep routes, control names and answers out of the goal. Add a new fixture and assertion in the owning harness for new side effects.
2. Choose basic, access, decision, spend or blind. Access and decisions require an authority test. Spend adds a cost test and blind adds isolation. Preserve risk coverage in the contract tests. Mobile tasks expand to phone and tablet. Mac and operator tasks run separately.
3. Review source changes against the catalog, including removed paths, localization, permissions, dynamic labels and shared models. Inventory is a change detector. It cannot decide whether the catalog is complete. Explain new and retired journeys in the change review. Only after comparing, regenerate the inventory in a temporary file, inspect its diff and replace the reviewed file. Never refresh it automatically in CI.
4. Push and pull request checks on the configured branches validate the inventory, exercise the graph and emit a plan and a copy comparison. The copy scanner counts common source literals and controls, including hidden ones. It highlights action labels over five words and other literals over eighteen words for inspection. Interpolation, localization, custom controls and wrapping require screen checks. A green build says nothing about human comprehension.

```sh
python3 -B scripts/check-boundary.py
python3 -B scripts/context_review.py inventory > "$RUN/proposed.json"
diff -u docs/production/context-surfaces.json "$RUN/proposed.json"
# After review and any new cases
cp "$RUN/proposed.json" docs/production/context-surfaces.json
python3 -B scripts/context_review.py check
python3 -B -m unittest discover -s scripts -p 'test_context*.py'
```

## Running the loops

Use a private, empty RUN directory outside the checkout. Record a full Git BASE ID and immutable CANDIDATE ID, tool versions, source digest and device configuration. Use a copy with fictional data and fake services. Never spend, contact a real recipient or disclose a prior blind answer. Run the full plan for a release. During development, start with a single failing case.

```sh
review_task() {
  python3 -B scripts/context_review.py "$@" --base "$BASE" --candidate "$CANDIDATE" --folder "$RUN"
}
review_task plan > "$RUN/plan.json"
review_task changes > "$RUN/copy.json"
review_task diagram --case listen-repair.phone > "$RUN/listener.mmd"
review_task queue
review_task packet --case listen-repair.phone --role runtime
review_task report > "$RUN/results.json"
```

The queue prints ready roles and records needing repair. Run it after each observation. A blocked role cannot receive a packet. The coordinator stages the recorded starting state. Only give the AI reviewer the relevant packet and synthetic interface. Use independent sessions for each role. Do not give first-use reviewers the catalog, expected outcome, previous findings or implementation. Use a fresh AI session for orientation after each fix. Keep optional TestFlight feedback separate from case files.

| Reviewer | What to observe |
|---|---|
| Runtime | Assert the right revision, allowed effect, denied path, persisted state after reopen and absence of extra effects. Preserve a trace with the actual outcome. |
| Orientation | A fresh AI session takes the role of a first-time user. Record purpose, first action, prediction, first wrong turn and conclusion. Coaching or unsafe conclusions fail. |
| Simplicity and verbosity | Compare two measured paths as described below. Check the shortest **safe** path and the clarity of its labels. |
| Consequence | Ask what changed, what remains, who acts next and how they know. Check local, queued, received and accepted separately. |
| Recovery | Interrupt, deny access or give stale data. Look for a reachable retry, alternate route, explicit handoff or safe exit. Never promote a permission error to consent. |
| Accessibility | Review observed focus order, labels, dynamic type, clipping, contrast, keyboard or assistive navigation in the simulator or local harness. Static images alone cannot establish this. |
| Expert | Repeat with a large set. Preserve precision, shortcuts, reversible edits, scope selection and a path to advanced controls. |
| Authority, cost, isolation | Try wrong identity and stale scope. Check immediate versus ongoing grants and replay with fake funds. Test clean entry, Back, relaunch and other devices for leaks. |
| Verification | An independent AI compares the walkthrough to the runtime evidence and the setback replay. Close only with zero open findings. |

### The simplicity loop

Measure matched viewports, font settings, fixtures and outcome. Count visible app words including errors, competing actionable choices on the first screen and deliberate steps through the safe conclusion. Count each required field entry as one step and one field. Leave discretionary inputs blank on the ordinary path. Justify each required input by the decision it protects. Reopen a completed local draft with the remaining-only filter active. An empty result must show a reachable next action or name the next owner. Verify optional notes and custom limits separately on the expert path. The ordinary saved-takes, default private approval and successful diagnostics journeys must need zero field entries. Explicit consent still counts as a step. Count required scrolling, confirmations and backtracking. Keep the screenshot and action sequence. For a first implementation compare with a simpler working prototype. Explain each increase separately in the record. If the change removes a necessary warning, precision control or recovery path, fail even if every count falls. Prefer one obvious action, everyday verbs, scope next to consent and details on demand. Fix the earliest ambiguity, then retest without hints.

## Private evidence contract

One JSON object per case, named for example `listen-repair.phone.json`. Keys are role names from the plan. Record attempts separately before replacing a failed record. Each passing value requires the following fields.

- `binding` from the case, `role`, `kind` (automation for runtime, ai for every other role), distinct pseudonymous `reviewer`, `result` equal to passed, `observed` as a specific description, and an empty `findings` array. Retain failed observations with result failed and the actual findings.
- `artifact` names a unique, nonempty regular file beside the JSON. Use a simple filename with letters, digits, underscores or hyphens and a single extension. `sha256` is the lowercase content digest. Reusing a trace across devices or roles fails. `parents` maps each direct predecessor to its current receipt from report, initially an empty object. `checks` is the exact boolean map returned by `expected_checks(role)` in the runner. Record true only for individually observed checks.
- Runtime requires `synthetic` true. Simplicity requires `before` and `after` with integer `words`, `actions`, `steps` and `fields`, a `required_inputs` list with one short justification per required field on the new path, a nonempty `decision`, and `reasons` keyed by exactly the measures that increased. Each reason must explain the tradeoff in at least three words. Orientation requires `unbriefed` true, integer `hints` zero and nonempty `first_action`, `prediction` and `explanation`.
- A report exits nonzero until every verification passes. Missing evidence stays untested. A failed prerequisite blocks descendants. A changed binding or predecessor is stale. Invalid metadata, altered traces or hints require investigation. Preserve old evidence, repair the first failure and re-run on the new inputs. The coordinator must independently verify identity, independence and artifact meaning. Digests cannot authenticate people.

For [gate-report.py](../../scripts/gate-report.py), keep case files alongside the private gate evidence. Use the usual candidate, tests, reviewer, result and artifact map. Add `base` and the reported `context_digest` to comprehension. Set its `parent_digest` to the integration record fingerprint and release's to the comprehension record fingerprint. Compute fingerprints with `context_review.fingerprint(record)` on the complete JSON object. Release still requires the existing build, installation, rollback and simulator checks. The tool never grants publication authority.
