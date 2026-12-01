# Built-in Usenet client — implementation record

Status: functional POC integrated on `feat/builtin-usenet`; product decisions are
settled. Implementation and validation use the user-authorized remote Docker runner.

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

## Implemented architecture

`native/mydia_usenet` embeds pinned, patched `usenet-dl` and `nntp-rs` sources.
A supervised OS process exposes a narrow authenticated loopback API, and receives
secrets over stdin. Mydia owns the lifecycle and UI. No upstream HTTP router,
standalone UI or separate operator-managed service is started.

`Mydia.Downloads.Usenet` registers a stable managed runtime client of type
`:usenet`, advertising only NZB support. Its Req adapter implements the existing
client contract. Indexers supply the NZB bytes through the normal acquisition
flow. Existing release ranking and client priority rules remain authoritative.

Typed configuration follows YAML → database → environment precedence. Provider
lists replace the previous list as a unit; stable IDs preserve saved passwords
on blank form submissions. The shared admin Settings modal provides provider
editing/testing and explicit enablement. Saving an enabled configuration checks
provider connections first. Environment-managed fields are locked. Common field names, order, source badges
and On/Off controls reuse the torrent settings components. The running engine
uses the same status badges/tiles, and the configured client appears in the
shared client list. Queue-state storage and the private API binding remain
internal deployment settings, excluded from ordinary setup submissions.

The engine persists transfer checkpoints privately in SQLite. NZB-content hashes
make repeated adds idempotent. Jobs stage into isolated per-job directories.
Repair/extraction remains nonterminal `checking`, with structured stage labels in
Downloads. Completion exposes only verified/extracted output to the existing
importer. Successful source cleanup follows Mydia's import/removal policy.

Terminal failures enter the existing blacklist/history handling, schedule an
existing replacement search and persist an Oban cleanup job before removing the
ephemeral download row. That cleanup waits for a queued replacement; unsuccessful
searches retain files. Provider outages/authentication failures pause downloads
instead of treating the release as bad.

The Dockerfile builds and includes the engine, PAR2 and 7z. The development shell
provides external tools and isolated paths/ports; native developers build the
executable and place it on PATH as documented in the engine README.

## Validation and operational limits

See `native/mydia_usenet/README.md` for reproducible commands, platform coverage
and explicit POC limits; `native/mydia_usenet/vendor/UPSTREAM.md` records patches.
The fixture suite establishes TLS/yEnc transfer, provider fallback, restart and
byte-preserving resume, real repair, passwords and extraction before completion.
Application tests establish adapter behavior, secrets, failure cleanup, existing
library import and common Settings/Downloads integration. Browser automation
exercises the actual provider editor and saved-password redaction.

This is a fixture-validated POC, not a claim of testing against a paid provider or
all release platforms. DirectUnpack is optional and defaults off; it never skips
final verification/extraction. Processing pause, path migration and release-wide
platform validation remain engineering hardening, not undecided product features.

Validation snapshot: 17 native tests (including real PAR2 and 7z), 307 affected
application/UI tests, and browser setup checks. The optimized Linux/musl executable
is built on the remote runner. `mix precommit` reached its full test phase after
formatting, Credo, translation and ratchet checks: 17,886 passed, nine failed.
Remaining failures are permission-sensitive deletion tests running as root,
local-address discovery in the isolated container, a seedbox deletion test and
two existing torrent VPN-confirmation tests on a runner without rqbit. No clean
full-suite pass or paid-provider validation is claimed.

## Pause/failure correction — 2026-12-01

Live checks found missing-article aborts reported as user pauses and remaining
uncommitted articles silently paused. Content aborts now have a separate transfer
cancellation token. Temporary transport failures get three attempts; remaining
active article checkpoints get up to three passes. Operational failures hold with
a visible reason and never blacklist a release. Plain single-file media may abort
early without recovery data; parity/archive jobs exhaust transfer and repair.
Failure status and reason publish together. Existing paused records stay untouched
and require explicit resume, as selected by the operator. Sandbox retains one
`Merge feat/builtin-usenet into sandbox` squash summary for the entire feature.

Validation: 23 native contract/config tests passed, including real PAR2/7z and
SQLite checkpoint fault injection; two focused upstream failure-classification
tests passed. Rust formatting and strict Clippy passed. Application precommit
completed formatting, Credo, gettext and ratchet checks, then reported 17,892
passes and the same nine unrelated failures listed in the prior runner baseline
(47 skipped, 451 excluded). No live deployment or automatic resume was performed.
