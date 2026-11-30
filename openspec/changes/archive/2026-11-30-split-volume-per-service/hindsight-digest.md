# Hindsight digest — split-volume-per-service

Archived: 2026-11-30 · Branch: `feat/split-volume-per-service` (landed via PR #49, `6cc0762`) + follow-ups #52 (`db4e028`), #53 · Type: compose + scripts + docs, capability `per-service-volumes`

## What was built

Each service got its own volume (`sead_core_data`, `edge_data`, `pin_data`,
`sourcedata_data`), with `edge_data` declared `external: true` so a node that
skips the migration fails loudly at `up` instead of starting edge-service
against an empty `edge.db` (D1). Two scripts shipped:

- `scripts/migrate_volumes.sh` — stop-the-stack migration: pre-flight, WAL
  checkpoint, copy db + `-wal` + `-shm`, `integrity_check` + per-table row
  counts on every copy, copy `edge.db.hwm` when present (D9), chown files and
  destination data dirs to the image user (D10), and only then rename the old
  `edge.db` to `edge.db.migrated` (D2). Idempotent, `--dry-run`, fails closed
  before the rename on any verification failure including an unreadable row
  count (D4).
- `scripts/backup_databases.sh` — explicit three-database list, never a glob,
  so `edge.db` (and any `*.hwm`) cannot be swept in (D5); runtime guard refuses
  a list that ever contains `edge.db` (task 3.4).

Docs: README volume section + `down -v` warning, `docs/update-runbook.md`
(`down`, owners-then-volumes in one stop), `docs/backup-runbook.md`,
`docs/org-key-rotation.md` reads `edge.db` from `edge_data`.

## Production execution (2026-11-30)

Both production edges migrated at `db4e028` with the runbook: `down` →
snapshot (`~/backups/sead_data-pre-volumesplit-*` + SHA256SUMS) → create
volumes → ownership check → migrate → `up -d` → verify. All six services
healthy on both; key_index identical before/after (edge1 max idx 303, edge key
249, 251 receipts; edge2 max idx 6, 5 receipts); gossip PeerIds unchanged;
`edge.db` renamed on both. Neither node had an `edge.db.hwm` — pre-existing
state, correctly left absent, never fabricated (D9).

## Key decisions

1. **`external: true` on `edge_data`** — converts silent leaf-reuse catastrophe
   into a loud startup failure (D1).
2. **Rename, never delete** (D2); **checkpoint + copy WAL** (D3); **verify
   before success** (D4) — the three migration safety properties.
3. **Unreadable row count = error** (#52): a failed `$(sqlite3 …)` in a piped
   `while` loop yields empty counts that compare equal; the fix reads the table
   list first, loops over a here-string, checks every exit status, and callers
   fail before the rename. Control test proved the pre-fix script renamed
   `edge.db` despite failing counts.
4. **`edge.db.hwm` travels with `edge.db`, never fabricated** (D9, #52).
5. **Destination `_data` dirs are chowned too** (D10, #53): `docker volume
   create` makes them root:root 755; SQLite cannot create `-wal`/`-shm` inside
   a root-owned dir even when the db file is owned.
6. **Backup excludes `edge.db` by construction** (D5) — explicit list +
   allow-list guard.

## Deviations from plan

- The original runbook stopped with `docker compose stop`; #48's network split
  made that wrong — the runbook now uses `down` (never `-v`) and runs the
  ownership migration before the volume migration, in the same stop.
- The proposal's migration did not anticipate `edge.db.hwm` (added by #52) or
  the destination-directory ownership (added by #53 after production hit it).

## Lessons learned

- **`docker volume create` creates `_data` root-owned.** A migration that
  chowns files but not the directory produces a "readonly database" crash-loop
  that looks like a permissions bug on the db file but is not. Verified on
  both edges 2026-11-30; now D10 + a spec scenario.
- **`git merge --ff-only origin/main` can fast-forward to a stale ref.** On
  edge2 the first pull silently stopped at an older commit and the migration
  script was absent (harmless fail). Fetch before pull is now in the runbook.
- **Empty-string equality is a silent verifier killer.** Any shell-based
  row-count comparison must check exit status and numeric-ness, not just
  string equality.
- The close-out card (kanban t_3e7eddbc) held correctly until the follow-up PR
  merged and both edges migrated with evidence — the evidence comments in
  `tasks.md` made the archive trivial.
