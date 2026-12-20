# Vendored engine patches

- `usenet-dl` 0.4.0: https://github.com/jvz-devx/usenet-dl,
  revision `c5d79e272bb44d1a00d9d5f4a2d901df9073a85a`.
- `nntp-rs` 0.3.0: crates.io release, VCS revision
  `71b2f6ba4a51fbca5a445efc2c92c120f897de7a`.

`usenet-dl` retains its MIT/Apache-2.0 licenses; `nntp-rs` retains its MIT license.
Cargo resolves these local paths and
pins other dependencies in the parent lockfile. Do not replace them with pristine
upstream versions without running the parent engine contract tests.

Local changes to `nntp-rs` preserve CRLF in ARTICLE responses for yEnc decoding
and discard pipelined connections with unread replies after errors or cancellation.

Local changes to `usenet-dl`:

- Try fallback providers on article failures, not only connection failures.
- Allow injected provider pools for deterministic TLS fixtures.
- Preserve partial files on resume; reject unsafe output names/symlinks.
- Locate yEnc after article headers, validate size/CRC/part bounds and reject
  undecodable content instead of treating raw bytes as a successful segment.
- Try repair when parity is available; fail missing articles without parity.
- Classify provider/storage failures separately from missing/corrupt articles;
  retry temporary transport errors and preserve operational holds.
- Keep content-abort cancellation separate from explicit user/shutdown pauses;
  only early-abort plain media jobs with no recovery files. Archive/parity jobs
  reach verification/repair instead of being condemned from a small sample.
- Retry pending article checkpoints, bound persistent storage failures, and
  publish terminal status and diagnostic atomically. Explicit resumes clear
  previous hold reasons; old paused jobs are never automatically resumed.
- Track processing as active work; publish completion and its actual output path
  only after successful verification/extraction.
- Preserve explicit pause, requeue interrupted shutdown work, reset failed
  articles on resume, coordinate queue admission with pause/cancellation, and
  await active work before deleting files. Bandwidth and provider-network waits honor cancellation.
- Always verify after DirectUnpack, discard speculative extraction before the
  final extraction, and retain all source data for Mydia-owned cleanup.
- Enforce free-space checks before queue admission/processing.
- Detect split 7z primary volumes and extract through a seekable multipart reader,
  rejecting missing/empty volumes without concatenating payloads.

Formatting follows the parent `cargo fmt --all` check. First-party regression
fixtures live in `../tests`; the private HTTP process boundary lives in `../src`.
