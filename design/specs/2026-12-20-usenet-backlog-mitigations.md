# Deterministic mitigations from the Talos queue audit

The December 20 read-only audit found 144 failed native jobs, 131 import-blocked
completed jobs, eight paused jobs, and 304 failed NZB submissions. Counts are a
snapshot, not an acceptance criterion. The following changes belong to existing
branches rather than a new parallel implementation.

## Implemented on fix/download-failure-recovery

- Multipart `.7z.001` detection and a seekable volume reader. Existing extraction
  handles the logical archive without a concatenated copy or whole-archive RAM
  buffer. Select the primary volume once, reject missing/empty volumes, and let
  archive verification reject truncated sets. The audit found 55 affected jobs.
- Terminal native failure cleanup no longer depends on finding a replacement.
  Require the app acquisition to be untracked and the native job still failed.
  A conditional delete checks native state under the same lock as resume and
  acquisition mutations. A stale cleanup never cancels a resumed download.
  Existing scheduled cleanup jobs use the new rule on their next execution.
- Compact older duplicate failed NZB fetch attempts to persistent failure
  events. Only rows with no client assignment, workspace or completion qualify.
  Require the same target, indexer and nonempty GUID; keep newest source evidence.
  Require the old recovery job to be terminal and its suppression deadline to
  have passed. Pending, missing, or ambiguous recovery state retains the row.
  This retires duplicate HTTP 429 records without deleting payloads or erasing
  cooldown evidence. It does not implement a general failed-download TTL.

## Implemented on feat/download-lifecycle

Reject a zero-byte source before destination creation, conflict adoption or copy.
Report `empty_media_file`, cancel automatic import retries, and retain the source
for explicit repair/re-download. The observed zero-byte job had retried 18 times
as `database_error`; a completed acquisition cannot become valid by repeating the
same placement. This does not prove why the engine originally completed it.

## Deferred: evidence or policy still needed

- **HTTP 429 scheduling:** persist typed response origin and Retry-After, then
  implement provider/release cooldowns and NZB caching. Thirteen saved bodies
  described a per-NZB daily quota; the other generic 429s cannot safely all inherit
  that quota. Compaction above retains one source record and does not claim to
  fix rate limiting or remove every 429 row.
- **Duplicate ownership conflicts:** keep reconciliation fail-closed. Prove
  target identity and immutable ownership before reusing an accepted NZB; do not
  delete an existing completed acquisition merely to let another grab proceed.
- **Unknown pauses and stalls:** add pause provenance, worker leases and unique
  verified-progress counters. Do not resume user pauses or delete a slow transfer
  by creation age. Tune phase budgets with recorded progress, not guessed TTLs.
- **Opaque episode/sample identity and leftover support files:** extend the
  content-identification branch only with fixtures that prove identity. The
  existing branch already handles container metadata and bounded probes. Neither
  file order nor a large size establishes episode identity or full integrity.
- **PAR2/RAR failures:** preserve tool exit diagnostics and recovery deficits;
  reproduce failures before changing repair decisions. A zero-filled header in
  an archive volume does not establish a provider or extractor root cause.
- **Native DB/removal errors:** reproduce the SQL failure and distinguish absent
  rows from broken operations. Generic HTTP 500 is not evidence of DB corruption.
- **Ghosts 2019/2021:** add target-ID/year fixtures before changing ranking or
  already-imported records. Same-title ambiguity needs explicit identity checks.
- **General retirement:** design a durable acquisition-history/tombstone model
  and bounded quarantine for unmatched media. Do not conflate compacting failed
  pre-submission rows with safe deletion of possibly recoverable media.

No production queue changes are part of this implementation. Regression tests
use isolated databases, Bypass and synthetic archives on the Talos devenv runner.
