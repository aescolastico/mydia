# Managed Usenet engine

Mydia's native NZB process embeds `usenet-dl` 0.4.0 and is supervised by
`Mydia.Downloads.Usenet.Manager`. It participates in the existing download client,
release selection, monitoring, replacement search and library import flows.
The patched dependencies and provenance are documented in [vendor/UPSTREAM.md](vendor/UPSTREAM.md).

## Setup

The Docker image builds and installs `mydia_usenet`, `par2` and `7z`. In native
development, enter the devenv shell, build the executable and put it on PATH
before starting Mydia:

```sh
cargo build --locked --manifest-path native/mydia_usenet/Cargo.toml
export PATH="$PWD/native/mydia_usenet/target/debug:$PATH"
./dev up
```

Open Configuration → Clients → Built-in Usenet → Configure. Add provider
hostnames, credentials, connection counts and priorities. Lower priority numbers
are tried first. Test providers, then explicitly enable the client and save.
All connections verify TLS certificates; there is no insecure production option.
The client accepts NZBs only through Mydia's existing acquisition flow.

The form shares the torrent client’s On/Off control, Download path, Keep free
(GB), Download limit (KiB/s), and configuration-source badges. It also controls
concurrency, client priority and optional DirectUnpack. The provider list is replaced as a whole by
each higher-priority config layer (YAML → database → environment); stable IDs
preserve blank passwords when editing. Saved passwords never populate browser
inputs. `MYDIA_USENET_PROVIDERS` accepts a JSON array of provider records; other
`MYDIA_USENET_*` names correspond to fields in `BuiltInUsenet.env_vars/0`.
Environment-managed fields are locked in Settings.

Mydia manages the queue database and restart checkpoints internally at
`/config/usenet`; this is not an ordinary setup field. Existing state locations
are preserved, with `MYDIA_USENET_STATE_PATH` available for deployment overrides.
The default download path is `/data/usenet`. Development
uses isolated per-worktree paths and an API port derived from the worktree base.
Keep state and staging on persistent storage. Do not relocate them with existing
jobs: this POC does not migrate queue state or staged files between directories.

## Runtime contract

The executable reads configuration through stdin, so credentials never appear in
process arguments. Its small bearer-authenticated API binds only to loopback.
A shutdown line or stdin EOF stops the engine. A state-directory lock prevents
two processes from opening the same queue; state and staging are canonicalized
and must not overlap. The manager restarts the child after crashes/config changes.

Each job owns `incomplete/download_<id>` beneath staging. NZB hashes make repeated
submission idempotent. Transfer checkpoints and explicit pauses survive restart.
Temporary provider failures get up to three attempts before a resumable operational
hold. Hold reasons appear on the Downloads page; resume clears the old reason.
Missing/corrupt content is failed only after available recovery data is considered.
Early aborts are limited to single plain media files without recovery files;
archive/parity jobs finish fetching before verification and repair decide success.
Content aborts never reuse the user-pause signal. Uncommitted article checkpoints
are retried for up to three passes; persistent storage problems produce a reasoned
hold rather than blacklisting the release. Failure status and its reason are
published atomically. Existing paused jobs remain paused until explicitly resumed.
Low-space jobs can be resumed after freeing space. Repair/extraction remains `checking` in the common
model, with Verifying, Repairing and Extracting labels. Only verified, extracted
output becomes completed and visible to the existing importer.

Successful staging is removed by Mydia after import. A terminal release failure
schedules the existing replacement search and a durable Oban cleanup job. Cleanup
removes untracked terminal failures independently of replacement success. The
native API rechecks terminal state under its mutation lock, so a resumed job
cannot be deleted by a stale cleanup observation. No upstream scheduled cleanup,
RSS, watched folders, scripts, standalone submission UI or independent library
organization is enabled.

## Validation

Run these inside the development toolchain:

```sh
cargo fmt --all --manifest-path native/mydia_usenet/Cargo.toml --check
cargo test --locked --manifest-path native/mydia_usenet/Cargo.toml -- --include-ignored
cargo clippy --locked --manifest-path native/mydia_usenet/Cargo.toml --all-targets --all-features -- -D warnings
./dev mix test test/mydia/downloads/usenet test/mydia_web/live/admin_usenet_test.exs
./dev mix precommit
```

The real PAR2/7z tests require both tools; checkpoint fault-injection tests require `sqlite3`. All must run with `--include-ignored`.
The initial runner is Alpine x86_64/musl, Rust 1.96.0, Elixir 1.20.4/OTP 29.
Static musl OpenSSL linking also requires `openssl-libs-static` and headers.

Rust contract tests cover configuration, local TLS/yEnc transfer, missing-article
fallback, cancellation during a stalled handshake, resumed byte equality, persistence, real PAR2 repair, password-protected
7z extraction, terminal missing-article failure, fast-fail classification, operational retries,
lost-checkpoint recovery and bounded storage holds, and ZIP transfer/extraction with
DirectUnpack both enabled and disabled. The test-only injected pool trusts the
fixture certificate; production configuration cannot opt into that behavior.
Application tests cover adapter normalization, layered secrets, replacement/cleanup,
real library import through the adapter, and Settings/Downloads rendering. A real
browser run covers multi-provider editing, disabled saves and password redaction.

## POC limits

Read-only live diagnostics have checked representative provider article availability and CRCs; automated tests use isolated TLS fixtures. ARM64, native Nix builds and a full release
image deployment still need their normal CI/platform checks. RAR is handled by
the pinned archive implementation but lacks a generated RAR fixture here.

DirectUnpack can extract during transfer; final verification and extraction run
again before publishing completion, so an early extraction never bypasses repair.
This trades duplicate work for correctness. Pause applies to queued/transferring
jobs; final repair/extraction cannot be paused. Cancellation waits for active
processing to finish before removing its files. Low-space pauses require manual
resume after freeing space. These operational limits are exposed honestly rather
than treating partial output as a completed download.
