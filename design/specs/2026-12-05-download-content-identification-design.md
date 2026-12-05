# Download content identification

Downloaded media can have an opaque name or no video extension. The observed
`file_72fc98dbd7bf84dd` is a Matroska video whose container title is
`Dynasties S01E02 Emperor`. ffprobe returns that identity and technical metadata
with an extensionless path and with an incorrect `.txt` suffix.

## Behavior

- Keep normal filename-based import as the fast path. Probe files rejected by
  the video-extension filter, and TV files whose names lack complete episode
  numbering, after excluding named samples/extras and standard metadata,
  subtitle, parity and image sidecars.
- Require a real video stream and a known container before admitting an
  unsupported extension. Audio-only files and attached cover images do not qualify.
- Derive the destination extension from the container. Keep the original path
  and name for source access, checkpoints, retries, and cleanup. The existing
  library rename setting still controls the rest of the destination filename.
- Recover episode numbering from container title or explicit season/episode
  tags. Validate show claims without target-bound parsing, against the known
  show's title and aliases. Reject conflicting tags, conflicting download
  episodes, incomplete numbering, and episodes absent from the known show.
- A single unidentified video may use an explicitly assigned download episode.
  A season pack or several unidentified files cannot all inherit that episode.
  Ambiguous files stay in the existing unresolved matching flow.
- Recovered movie files also reject conflicting TV identity or an explicit
  embedded movie title/year that contradicts the requested movie. Generic mux
  comments and absent tags continue to use the known download identity.
- Manual matching supplies identity, while content probing still supplies the
  destination extension for an unsupported source suffix when possible. Preserve
  the existing explicit force-import override if probing is inconclusive.
- Preserve separate episodes when source folders reuse the same opaque basename.
  Cross-episode destination collisions gain a deterministic season/episode
  suffix; retries reuse that path without consuming the conflict budget for
  competing versions of one episode.
- Bound each local ffprobe process by an absolute deadline and output limit.
  Unavailable probing, malformed output, and operational errors remain unknown
  in diagnostics; they must not become proof that a download is junk.

No fingerprinting, external metadata lookup, source renaming, or inference from
file order/duration is introduced. Header probing does not prove full-file
integrity. Existing filename imports retain their behavior when probing cannot
provide additional information.

## Dependency and validation

The feature branches from `fix/download-acquisition-errors` and incorporates the
latest `feat/download-lifecycle` dependency. Sandbox receives one squash commit
for this branch after its download dependencies.

Tests use real tiny Matroska files plus bounded subprocess shims. Cover source
ownership and retained bytes, detected suffixes with library renaming on/off,
embedded and missing/conflicting identities, multiple-file ambiguity, explicit
manual matching, retry idempotency, and probe failures. Run these and precommit
on the remote devenv runner selected by the user.
