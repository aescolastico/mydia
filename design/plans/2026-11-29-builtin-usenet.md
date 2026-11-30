# Built-in Usenet client — implementation plan

Status: implementation started on `feat/builtin-usenet`; product scope confirmed.

## Implementation progress — 2026-11-29

- Created an isolated worktree from refreshed `origin/master` (`b45d1ba7b`).
- Added `native/mydia_usenet` with a pinned engine dependency, lockfile, and typed
  configuration boundary enforcing Mydia ownership, provider ordering, TLS,
  credential redaction, staging separation, and the selected resource controls.
- Added configuration tests and real queue-persistence, PAR2 repair, ZIP, and
  password-protected 7z checks. No provider account is used.
- Source inspection found required engine changes around article fallback,
  checkpoint preservation, premature completion, DirectUnpack verification, and
  cancellation. See `native/mydia_usenet/README.md` for exact findings and the
  distinction between tested contracts and source observations.
- The local NNTP fixture needs a trusted test TLS seam; plaintext is not supported
  by the underlying connector. End-to-end transfer is not yet validated.
- The engine is not registered or enabled in Mydia. Supervision, the adapter,
  settings UI, import integration, and release packaging remain to implement after
  the compatibility gate. This checkpoint does not complete step 1.

## Outcome

Add a Mydia-managed NZB download client powered by
[usenet-dl](https://github.com/jvz-devx/usenet-dl). Configure providers in Mydia,
select releases through Mydia, follow progress in Downloads, and import through
the existing library pipeline. It should feel like the built-in torrent client:
one installation, familiar settings and controls, and no separately administered
download application.

## Confirmed scope

The user selected these requirements on 2026-11-29:

- Complete automatic flow: indexer/search result → NZB → download → verification
  and repair where needed → extraction → normal Mydia library import.
- Pause, resume, cancel, and recovery across application restarts.
- Multiple NNTP servers with primary/fallback priorities.
- After retries and repair are exhausted, use Mydia's failed-download handling
  and replacement search for an unrecoverable release.
- Preserve existing release ranking and client priorities when selecting between
  torrents and Usenet; do not introduce a protocol preference.
- Try NZB-supplied passwords. Missing or incorrect passwords that prevent
  extraction are release failures handled by replacement search. Manual password
  entry/retry is outside v1.
- Expose a speed limit, concurrent download limit, per-provider connection limits,
  and low-disk protection. Scheduling and quiet hours are outside v1.
- Enable explicitly after provider setup and testing.
- Delete files from a terminally failed download once a replacement is queued.
  Until that trigger, retain them unless manually deleted; no timed cleanup was
  selected. Successfully extracted output awaiting import is not failed-download
  cleanup material.
- Use direct TLS provider connections; VPN support is outside v1.
- Verify TLS certificates by default and provide connection tests in Settings.
- Show distinct Repairing and Extracting stages in Downloads. Remove successful
  download staging data only after library import succeeds and existing removal
  rules permit it.
- Include optional DirectUnpack in v1: extraction can overlap downloading, but
  library import always waits for successful verification/repair and extraction.
- Defer per-provider usage caps for metered/block accounts.

## Product boundary and exclusions

All ten product decisions raised during planning are resolved. Mydia is the media
orchestration application; this component supplies Usenet transfer and processing.
It must not become a standalone NZB application's manual-workload interface.

Manual NZB file/URL submission, watched folders, and separate RSS automation are
excluded by design, not tentative additions awaiting approval. Internal NZB
submission from Mydia's existing search/indexer flow remains required. Keep
upstream scripts, webhooks, and independent library organization disabled.

Other v1 exclusions: protocol preference settings, manual password entry/retry,
speed schedules/quiet hours, provider usage caps, and VPN integration.

## Engineering decisions and validation ownership

The implementation owner resolves these through source inspection and the
compatibility harness, rather than asking the user to choose internal mechanisms:

- Use a supervised first-party Rust executable with a private authenticated
  loopback API, following the managed torrent client pattern. Verify whether the
  upstream API meets the contract; add a narrow control layer where necessary.
- Pin the upstream revision, identify required repair/extraction tools, and prove
  supported release builds. Repair and provider fallback are required outcomes,
  not optional capabilities to decide later.
- Specify provider-list merge semantics, stable IDs, interrupted-add recovery,
  event/snapshot reconciliation, and restart-safe persistence in the detailed
  implementation design. Preserve the established configuration precedence.
- Trace the existing replacement-search path and integrate with it. Source
  inspection determines the hook; the confirmed policy above determines behavior.
- Supply structured processing detail for the confirmed Repairing/Extracting UI;
  inspect the shared model to determine where that data belongs.
- Default the optional DirectUnpack toggle to off. This is an implementation
  default; the user selected availability of the feature, not its initial value.

Technical checks may change internal implementation details. A finding that would
reduce confirmed functionality, require separate operator-managed services, or
change product behavior must be brought back to the user explicitly. It does not
silently reopen the agreed scope. Remaining engineering work establishes how to
meet the confirmed requirements, not which product features to include.

## Existing integration points

These observations were rechecked in the isolated implementation worktree from
`origin/master`. No matching Usenet worktree was present before creating it.

- `lib/mydia/downloads/built_in.ex` publishes the managed torrent engine as a
  regular runtime download client. Its manager applies layered settings and
  controls an isolated supervision tree.
- `lib/mydia/downloads/built_in/engine.ex` runs rqbit as a supervised OS child
  through a Port, with shutdown, orphan handling, and bounded crash backoff.
  “Native” does not require loading the new engine into the BEAM as a NIF.
- `lib/mydia/downloads/client.ex` is the common adapter contract. Existing
  SABnzbd/NZBGet clients use it despite its torrent-oriented callback names.
- `lib/mydia/downloads/structs/download_status.ex` already treats verification,
  repair, and extraction as `:checking`, distinct from terminal `:completed`.
- `lib/mydia/jobs/download_monitor.ex` handles completion, imports, and failures.
  Its terminal-failure path records an event and blacklist entry, then removes
  the ephemeral download row. Failed-file cleanup must therefore retain a durable
  reference to the engine job and its staging directory outside that deleted row.
- `lib/mydia/downloads/client/failure_category.ex` supplies diagnostic failure
  categories, but those categories do not change blacklist policy.
- `test/mydia/jobs/usenet_import_integration_test.exs` provides existing Usenet
  integration coverage to extend.
- `lib/mydia/config/README.md` and built-in torrent settings establish YAML → DB
  → environment precedence, environment-locked fields, and secret handling.

## Architecture direction

Package a small first-party Rust executable embedding `usenet-dl`, managed by a
dedicated `Mydia.Downloads.BuiltInUsenet` supervision tree. Use the established
managed-client/runtime-registration pattern and a dedicated Usenet adapter/type.
Keep the torrent client's stable identity and persisted references intact.

Use a private, authenticated loopback control API, with Elixir requests through
Req; the compatibility spike determines the necessary control layer. Mydia starts
and stops the child; operators configure it entirely through Mydia. No public upstream UI or API is
needed. Disable upstream RSS, folder watching, scripts, webhooks, and independent
library organization. Avoid a general download-manager refactor for this feature.

Ownership:

- Mydia owns release ranking, client selection, media association, user settings,
  failure/replacement policy, import, library naming, and final cleanup decisions.
- The engine owns NNTP connections, article fetching, transfer queue execution,
  durable transfer checkpoints, verification/repair, and extraction into staging.
- The adapter owns stable ID mapping and normalization into Mydia's status/error
  structs. Completion means verified, extracted output is ready for import.
- Engine persistence is private transfer state, separate from Mydia's SQLite or
  PostgreSQL database. Reconcile both stores after restarts and interrupted adds;
  do not allow duplicate downloads or duplicate imports.

## Implementation sequence

### 1. Prove the dependency and runtime contract

Inspect and pin an exact upstream revision and its dependency graph. The
[README](https://github.com/jvz-devx/usenet-dl#readme) advertises persistence,
post-processing, and events, but also lists repair limitations. The inspected
[library source](https://raw.githubusercontent.com/jvz-devx/usenet-dl/main/src/lib.rs)
exports `ParityHandler` and `CliParityHandler`; that is evidence of an integration
surface, not proof of working repair. The inspected
[manifest](https://raw.githubusercontent.com/jvz-devx/usenet-dl/main/Cargo.toml)
declares Rust 1.93 and archive dependencies. Source and README differ enough that
the plan must not promise capabilities based on documentation alone.

Build a small fixture-driven harness and establish:

- Primary-before-fallback behavior for missing articles and provider failures;
  a server priority setting alone is insufficient evidence.
- Successful repair of deliberately damaged data, insufficient-parity failure,
  RAR/7z/ZIP extraction, NZB password propagation, and obfuscated filenames.
- DirectUnpack overlapping download safely, including a later repair that changes
  archive data: incomplete or invalid extracted output cannot become importable.
- Crash recovery, pause/resume semantics, cancellation during post-processing,
  durable job identifiers, and safe shutdown of archive/repair subprocesses.
- Which external tools are actually required, their packaging/licensing, and
  compatibility with supported container architectures, musl, and native dev.
- Whether the upstream API is an adequate private boundary or needs a narrow
  first-party control layer; events must support snapshot resynchronization.

Exit criterion: demonstrate the complete download/repair/extract lifecycle and
document any required pinned patch or upstream contribution. If fallback or repair
is incomplete, implement the missing contract. If that cannot meet the confirmed
requirements, report the concrete blocker and request a scope decision; do not
silently ship a download-only implementation under the confirmed requirements.

### 2. Add configuration, packaging, and lifecycle

Add a `built_in_usenet` config section, typed runtime structs, settings context,
and ordered provider entries with stable IDs. Define nested provider overlay
semantics explicitly: the existing flat torrent overlay does not establish them.
Preserve environment precedence, blank-secret preservation, and redaction.
Expose the confirmed resource controls and an optional DirectUnpack toggle.
Explicit enablement follows provider setup/testing; saving providers alone does
not activate the client. Connection testing must also work while it is disabled.

Add the executable to development and release packaging with its required repair
and archive tools. Supervise startup, readiness, bounded restarts, and shutdown.
Use isolated state/staging directories and worktree-specific control endpoints.
Keep credentials out of command-line arguments and logs. Apply live settings when
supported; restart only for effective changes that require it, preserving jobs.
An engine failure must leave the rest of Mydia usable and show a clear status.

### 3. Implement the adapter and queue integration

Register a stable managed Usenet identity and protocol capability, updating all
relevant config enums, routing, runtime lists, and UI/API type mappings. Reuse the
existing indexer fetch path and Req rather than transferring indexer credentials
or URL fetching policy into the engine.

Implement add/list/status/pause/resume/remove and connection testing. Preserve
media associations and reconcile an engine add that succeeds before its Mydia
record is committed. Use per-job output directories and scoped file paths.
Distinguish removing a job from deleting data, honoring existing client controls.

### 4. Integrate processing, failure handling, and imports

Normalize queued/downloading/paused/checking/completed/error states. Expose the
specific checking stage as structured detail, extending the shared model where
necessary. A transfer reaching 100% must not trigger import while repair
or extraction remains active. Never expose archive contents as finished media
during partial extraction. With DirectUnpack enabled, show overlapping work
without implying the download or processing is complete. Bound processing
concurrency and account for extraction space in low-disk protection. Pause and
cancel must coordinate fetching and processing without exposing partial output.

Reconcile snapshots after reconnects; event delivery is an optimization, not the
sole source of truth. Confirm how the existing search machinery schedules a
replacement after failure; do not assume deleting the failed row triggers an
immediate search. Preserve existing limits and duplicate/blacklist rules.
Persist cleanup ownership before removing a failed Mydia row. Link the failed
engine job to a successfully queued replacement for the same acquisition; only
that confirmed event authorizes automatic deletion of the failed job's files.
Make cleanup idempotent and recoverable after a crash, including one between
replacement submission and cleanup scheduling. A failed search or failed queue
submission does not trigger deletion. Support manual deletion when no replacement
is found, and keep failed staging data covered by disk-space accounting.

Treat provider authentication, TLS errors, temporary outages, missing repair tools,
and low disk space as actionable operational problems. They must not blacklist
healthy releases or cause an endless replacement loop. Only terminal
release-specific failures enter the existing failure/replacement path.

Import through the existing media/library/storage contexts, including configured
remote storage destinations. Keep transfer and extraction on local staging.
Retain recoverable output after an import failure and delete staging only when
Mydia's import/removal rules permit it. Prevent extraction outside the job root
and ensure cleanup cannot remove another job or imported library data.

### 5. Build the Mydia UI

Extend Download Clients settings with a Built-in Usenet panel and provider editor,
test actions, enable/disable state, effective configuration, and useful errors.
Use existing core components, domain components, layouts, and gettext conventions.
Downloads uses the existing list, drawer, activity history, and controls, with
plain stage labels such as “Repairing” and “Extracting.” Hide torrent-only fields
and seeding controls for NZB jobs. Keep basic setup short; place tuning in advanced
settings. Include the confirmed speed, concurrency, provider-connection, disk
protection, and DirectUnpack controls; omit standalone NZB intake and automation.

### 6. Validate and document

Use deterministic NNTP/engine fixtures rather than requiring live accounts in CI.
Cover fallback, repair, passwords, outages, low disk, restart reconciliation,
duplicate submission, concurrent completion, safe cancellation/removal, and import
failure/retry. Verify extracting jobs do not trigger stall replacement or early
import, including DirectUnpack followed by repair. Verify failed data is deleted
only after replacement queueing succeeds, survives unsuccessful replacement
attempts, and can be cleaned after the original download row is gone. Test mixed
torrent/Usenet routing without changing existing ranking and client priorities.

Add config/secret/reload tests and focused LiveView tests. Exercise actual packaged
repair/extraction in supported release images; verify application persistence with
both SQLite and PostgreSQL. Run relevant Rust checks and `./dev mix precommit`.
Document provider setup, staging space requirements, recovery behavior, and the
confirmed limitations. Commit the final design/spec with implementation changes.

## Planning validation

The user authorized host git and host/container tools for this task because local
Nix/devenv is unavailable. Builds use the existing `mydia:ad-hoc-test` image on the
configured remote Docker host, in the isolated `mydia-usenet-dev` container.

The full `mix precommit` attempt against a current source snapshot was unsuccessful:
the reused Elixir build cache emitted module-redefinition warnings, and ratchet
could not find a merge base because the snapshot has no Git metadata. No full
application test pass is claimed. The new crate is checked separately with the
repository's pinned Rust version, including the external-tool tests.
