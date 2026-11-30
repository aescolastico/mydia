# Managed Usenet engine

Initial implementation of Mydia's Rust engine boundary, pinned to `usenet-dl`
0.4.0 at `c5d79e272bb44d1a00d9d5f4a2d901df9073a85a`, with transitive dependencies
locked in `Cargo.lock`. This crate is not yet an executable or registered download
client. Do not enable it in application startup or release packaging yet.

`EngineConfig` accepts only Mydia-owned settings, validates them without I/O, and
constructs upstream configuration. Provider order follows stable priority sorting;
credentials are redacted from debug output. The internal API binds to loopback
with a required key. Transfer and processing use local staging. Upstream scripts,
RSS, watched folders, schedules, and automatic cleanup stay disabled. The optional
DirectUnpack toggle defaults off. The public upstream configuration type contains
secrets in its `Debug` implementation: never log it.

The eventual process host must preflight executable paths, canonicalize directories
and reject symlink overlap, create the state directory with appropriate permissions,
and assign an isolated destination to every submitted job. It must expose a narrow
control API; starting the entire upstream REST router would expose operations
outside Mydia's ownership boundary.

## Checks

Inside the repository development environment:

```sh
cargo test --locked --manifest-path native/mydia_usenet/Cargo.toml
cargo fmt --manifest-path native/mydia_usenet/Cargo.toml --check
cargo clippy --locked --manifest-path native/mydia_usenet/Cargo.toml --all-targets --all-features -- -D warnings
```

The real PAR2 repair and encrypted 7z tests require `par2` and `7z` on PATH. They
are explicitly ignored in the tool-free run; the release compatibility gate must
run them, not silently skip them:

```sh
cargo test --locked --manifest-path native/mydia_usenet/Cargo.toml -- --include-ignored
```

The initial remote Alpine runner used Rust 1.96.0, `par2cmdline`, `7zip`, and
`openssl-libs-static` (plus its existing compiler and OpenSSL headers). Static
OpenSSL libraries are necessary for this dependency graph's default musl linking.
No provider account or live Usenet traffic is used by these tests.

## Compatibility status

Executable fixtures establish:

- Queue ID, explicit pause, and NZB metadata passwords persist across a clean
  shutdown and reopening the engine database; resume requeues the item.
- ZIP extraction preserves the input archive for Mydia-owned cleanup.
- Real PAR2 verification detects damaged bytes and repairs them back to the
  original contents.
- Encrypted 7z extraction rejects a wrong password and accepts the NZB password.

These checks do **not** establish article-level recovery, fallback fetching,
end-to-end transfer, RAR/DirectUnpack correctness, or safe cancellation during
processing. Source inspection identifies the following work before integration:

| Area | Finding at the pinned revision | Required follow-up |
| --- | --- | --- |
| Provider fallback | `NntpArticleProvider::fetch_articles` returns the first connected pool's fetch result, including an article error; only pool acquisition errors try the next provider. | Implement fallback on missing articles and classify operational errors without blacklisting releases. |
| Article recovery | `OutputFiles::create` uses `File::create`, truncating existing output, while resume fetches only pending articles. | Preserve and validate checkpointed bytes; reproduce interruption and prove final byte equality. |
| Completion | Transfer finalization writes `Status::Complete` before launching post-processing. | Make readiness authoritative only after successful processing; polling cannot trust this intermediate state. |
| DirectUnpack | The successful DirectUnpack branch skips verify/repair/extract and goes to move/cleanup. | Preserve verification/repair requirements and invalidate/re-extract output affected by repair. |
| Cancellation | `cancel` removes temporary data and the DB row; processing work needs separate coordination. | Implement the requested keep/delete semantics and await processing termination before removal. |
| NNTP fixture | `ServerConfig.tls` is not forwarded by the upstream conversion; nntp-rs always performs TLS with public WebPKI roots. | Add an injected connector or test trust-root seam for deterministic local TLS fixtures, without weakening production certificate verification. |

An exploratory plaintext NNTP fixture timed out at TLS negotiation, before any
article fetch. Those timeouts are not evidence that the transfer regressions were
reproduced. The retained tests exercise only the contracts listed above.

The next milestone is a reproducible patched engine dependency plus the missing
transfer/processing regression tests. Then add supervision, the Elixir adapter,
layered settings, cleanup ownership, and the existing Mydia UI integration described
in `design/plans/2026-11-29-builtin-usenet.md`. The agreed product scope is unchanged.
