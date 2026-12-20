# Reject empty completed media before placement

The December 20 Talos audit found an empty completed MKV being retried as a
transient database error for eleven days. Its actual changeset failure was
`size > 0`; both the source and pre-existing destination were zero bytes.

The existing placement stat guard now rejects a zero-byte source before creating
a destination directory, adopting a conflicting path, or copying bytes. The job
records `empty_media_file` with the source path and cancels automatic retries.
It retains the source and allows explicit retry after source repair. Positive
sizes still follow the existing size-change, workspace and conflict guards.

This is an import-boundary mitigation, not a diagnosis of why the native engine
published completion. Automatic deletion of unknown partial media and engine
completion policy changes need separate fixtures. The recovery branch carries
broader audit findings and deferred proposals in its December 20 mitigation note.

Regression coverage drives the real MediaImport worker through a stub client,
asserting terminal classification, absent destination/library records, no next
retry, and retained source. Validation uses the Talos devenv runner.
