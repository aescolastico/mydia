# Download compatibility and retained failure recovery

## Evidence and order of work

The live queue was inspected before changing failure policy. Multipart RAR jobs
failed on their second volume even when all articles succeeded; two complete
volumes from one affected release matched their PAR2 MD5 checksums. Final
extraction incorrectly treated each volume as an independent archive.

An opaque four-episode download contained valid Matroska files without embedded
episode tags. Its original episode filenames remained in bracketed NZB subjects,
but the quoted filename was empty. A separate movie contained a Portuguese title
confirmed by the configured metadata relay as an official translation of the
selected movie and year. These are compatibility problems, not proven bad sources.

Other releases had article bodies unavailable from the configured provider.
Some missing bodies still had retrievable headers, so a successful NNTP STAT
alone does not establish usable content. Historical native database failures
could not be attributed precisely from the surviving evidence.

Separately, insertion currently commits the native download, files, and article
batches independently. A duplicate article ID in a later batch can leave a queued
partial acquisition despite returning an error. This is independently testable;
it does not establish the cause of the historical database failures.

Failure events and search jobs showed that native failures already scheduled
alternatives. Both search worker slots subsequently remained in Req's retry sleep
while fetching releases, leaving replacement and periodic searches unexecuted.
Retained grab errors and unresolved imports also released occupancy without
scheduling alternatives or excluding the same release from automatic ranking.

## Changes

- Select only each RAR set's primary volume in final, direct, and nested
  extraction. A continuation-only set is an explicit incomplete archive.
- Recover an unambiguous safe filename from bracketed NZB subjects when a usable
  quoted filename is absent. Preserve the opaque fallback when uncertain.
- Expose safe historical filename hints for owned native payloads. Import checks
  workspace, discovered path, actual video content, show, and episode agreement;
  source names and bytes remain unchanged.
- Confirm otherwise conflicting embedded movie titles through official
  translations for the selected TMDB ID and year, using the configured relay.
  Bound the lookup and leave failures unresolved.
- Bound release acquisition and disable unbounded in-request HTTP retry waits,
  so a remote Retry-After cannot occupy the search queue indefinitely.
- Commit native download, workspace, files, articles, and password metadata as
  one transaction, publishing queue events only after it succeeds.
- Reconcile retained failures idempotently. Give eligible old unresolved native
  payloads one opportunity to use the new identification support before searching
  again. Preserve partial and manual imports. Schedule delayed alternatives and
  suppress the same retained source only for its target during automatic search;
  do not turn operational failures into global release bans.

## Validation

Regression coverage uses synthetic archive-volume names, NZB subjects, native API
fixtures, local probe stubs, Bypass HTTP responses, and database-backed recovery
tests. Validation runs through the remote devenv toolchain. Live inspection is
read-only; branch integration does not itself deploy or modify the live queue.
