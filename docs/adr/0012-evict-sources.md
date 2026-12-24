# ADR-0012: Delete old sources the mirror holds

- **Status:** accepted
- **Date:** 2026-12-24
- **Deciders:** maintainer

## Context

- Every JSONL session is on disk twice: at its source and in the mirror (ADR-0011). On 2026-12-22 the Claude Code source was 22.9 GB, 16.8 GB of it over 30 days old; the mirror held its share at about a quarter of the size.
- `cleanupPeriodDays` (ADR-0003) can delete sources, but it does not know what the mirror holds. The mirror had gone five weeks without a sync.
- A runtime resumes a session only from its source files.

## Decision

- `just evict` lists, and with `--apply` deletes, sessions whose every line file is over 30 days old (`--days`) and equal to its `ok` manifest row in size, mtime and sha256. Before deleting, the mirror must rebuild every one of those files, and no running process may name the session. A session goes whole or stays whole.
- `just restore ID` writes a session's files back byte for byte, checks each hash first, and never overwrites. Restored files get the current mtime, so they stay for another full period.
- Files varve does not retain (tool results, sidecar JSON) are left in place.
- `cleanupPeriodDays` stays at 99999. varve is the only thing that deletes a source.

**Rejected:** lowering `cleanupPeriodDays`, which would delete sessions a late sync had not retained.

## Consequences

**Positive**
- A session over 30 days old costs about a quarter of its source size.
- ADR-0003 holds: every retained byte stays in the record.

**Negative**
- An evicted session must be restored before it can be resumed. A runtime that starts a new, shorter file under the same name makes that file `diverged`, which `just check` reports.
- After eviction the mirror is the only copy.
