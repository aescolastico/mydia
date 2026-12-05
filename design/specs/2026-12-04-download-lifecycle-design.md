# Tracked download lifecycle

Downloads remain in the queue until their required files have been imported and
registered in the library. Client completion is a transport milestone, not the
completion of the user's request. Seeding and cleanup are separate outcomes.

## Ownership

Allocate Mydia's UUID before submitting to a client. New managed acquisitions use
`<download root>/<uuid>/payload/` and `<download root>/<uuid>/extracted/`. Persist
the workspace and client identity. Built-in torrents, built-in Usenet and local
debrid fetches use this layout. External clients retain their own layout and are
scoped by explicit file lists and path mappings. Existing jobs retain their
recorded paths; no live torrents are relocated during upgrade.

There is no incomplete-to-complete directory move. Extraction may write only
inside the download's extracted directory. Source retention and deletion follow
recorded ownership and successful library registration, never a release title.

## Lifecycle and execution

The durable stage is grabbing, downloading, verifying, repairing, extracting,
waiting_import, importing or complete. Execution state distinguishes queued,
running, retrying, blocked and complete. The row includes the attempt, current
file, measurable progress, last activity, error and retry time. Client transport
state remains available independently, including seeding during import.

Use Oban for imports. The completion milestone, waiting_import state and job
insertion commit together. Serialize work for each download and checkpoint each
file's placement and registration. Never hold a database transaction during
network requests or filesystem work. Restart recovery and periodic reconciliation
repair missing work without racing a live worker. Retry infrastructure errors;
retain actionable blocked states for mapping, matching and password failures.

Partial and early imports share the file ledger. A partial success does not mark
the whole download complete. Intentionally excluded files do not block completion.
Sources remain available until the corresponding library records are committed.

## Progress and visibility

Show a labeled stage progress bar in the existing download row and drawer.
Copies report bytes and files; hardlinks finish immediately. Native processing
reports measurable progress where available. Unknown percentages remain
indeterminate and show the operation and last activity. Throttle persistence and
broadcasts; never write once per small I/O chunk. Unexpected errors are visible,
and a database outage is not represented as healthy progress.

## Integration

The feature branches directly from `feat/builtin-usenet`. That branch is its PR
base until the Usenet feature lands upstream. Keep feature dependencies in the Git
ancestry so the lifecycle PR contains only the lifecycle delta.

The old import-fix branch is not a separate prerequisite. Lifecycle replaces its
scheduling and retry approach while retaining raw file copying, startup recovery,
per-download serialization and source-size validation as part of this feature.
The old fix branch contains sandbox history and remains untouched.

Sandbox is the local instance build target, never a feature or PR base, and is not
published. Integrate the finished feature there with one
`Merge feat/download-lifecycle into sandbox` commit. Preserve unrelated local edits.

The unstaged Usenet publication patch is superseded: keep its isolation and
source-retention test requirements, not the complete-directory move.
