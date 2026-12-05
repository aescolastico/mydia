# Download lifecycle implementation

PR base: `feat/builtin-usenet`. Retained import-reliability safeguards are part of
the lifecycle implementation; no separate import-fix dependency is required.
Sandbox is only the local integration target.

1. Add durable activity state, per-file import checkpoints and stage events.
2. Atomically schedule completed downloads for import; reconcile interrupted and
   missing jobs. Surface unexpected failures and retain partial work.
3. Allocate UUIDs before all managed submissions and enforce stable workspaces.
   Update native Usenet paths and extraction error propagation; keep old jobs readable.
4. Instrument placement and native processing, throttle progress persistence, and
   render stage progress, errors and retry information in the existing queue.
5. Verify recovery with real Oban execution, database failures, duplicate workers,
   restarts, cancellation, failed extraction and same-name downloads. Cover SQLite,
   PostgreSQL, early imports, external clients and storage placement. Run precommit
   and Rust checks in the remote devenv environment before integration.
