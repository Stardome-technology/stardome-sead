# Tasks: Per-Service Volumes, Migration and Backup

Specs: `per-service-volumes`. Design: `design.md`.

## 1. Compose — per-service volumes

- [x] 1.1 Give each service its own volume in `compose.yaml`: `sead_core_data`, `edge_data`,
  `pin_data`, `sourcedata_data`, each mounted at `/data`.
- [x] 1.2 Declare `edge_data` as `external: true` with a fixed `name:`, so Compose never creates or
  removes it.
- [x] 1.3 Declare the other three as normal named volumes.
- [x] 1.4 Update the hardening comment in `compose.production.yaml` that refers to `sead_data`, and
  the header comment in `compose.yaml` about the volume holding the XMSS indices.
- [x] 1.5 Decide the orphan `stardome-sead_pin_data` volume: remove it in the migration, or document
  it as unused. (Decided: documented as unused, D8.)

**Quality Gate:** `docker compose -f compose.yaml -f compose.production.yaml config` resolves; each
service shows a distinct volume; `edge_data` shows `external: true`; the CI compose check still passes.

## 2. Migration script

- [x] 2.1 Write the migration script: pre-flight (stack stopped, source volume present, destination
  volumes present, free space), `--dry-run`, idempotency check.
- [x] 2.2 For each database: `PRAGMA wal_checkpoint(TRUNCATE)`, copy `db` + `-wal` + `-shm`, then
  `PRAGMA integrity_check` on the copy and a per-table row count compared to the source. A row count
  that cannot be read (failed `sqlite3`, empty or non-numeric result) is an explicit error, never an
  empty value that compares equal.
- [x] 2.3 After all copies verify, rename `sead_data/edge.db` to `sead_data/edge.db.migrated`.
- [x] 2.4 Preserve ownership `10001:10001`, read from `scripts/image-user.env`, on the copied files
  **and on each destination volume's data directory** (`docker volume create` makes `_data`
  root-owned; SQLite cannot create `-wal`/`-shm` inside a root-owned directory even when the db file
  is owned — verified on both production edges, 2026-11-30).
- [x] 2.5 Fail closed: any verification failure — an unreadable row count included — aborts before
  the rename, leaving the source intact.
- [x] 2.6 Copy edge-service's high-water mark `edge.db.hwm` beside `edge.db` when the source has one,
  verify the copy byte for byte, and give it the image user's owner. A source without one migrates
  without it; the script never creates a mark.

**Quality Gate:** run against a **copy** of the live volume: row counts identical per table for all
four databases, `integrity_check` `ok` on each, second run is a no-op, `--dry-run` modifies nothing,
and a deliberately truncated copy aborts before the rename.

## 3. Backup script

- [x] 3.1 Write the backup script with an explicit database list (`sead.db`, `sourcedata.db`,
  `pin-service.db`) — never a glob, so `edge.db` cannot be included by accident (nor `edge.db.hwm`).
- [x] 3.2 Checkpoint each database before copying; run `PRAGMA integrity_check` on each copy.
- [x] 3.3 Write to a host directory (`/var/backups/sead` by default, configurable), timestamped.
- [x] 3.4 Refuse to run if `edge.db` would be included, as a guard against future edits.

**Quality Gate:** backup of the three databases succeeds with `integrity_check` `ok` on each; the
output contains no `edge.db`; the guard fires if `edge.db` is added to the list.

## 4. Documentation

- [x] 4.1 README: update the volume section to the per-service layout; state that losing or restoring
  a stale `edge.db` requires an edge key rotation; warn against `docker compose down -v`.
- [x] 4.2 New update runbook: verify the working tree (`git diff --quiet origin/main -- compose.yaml
  compose.production.yaml` must be empty; clear the stale flag with `git checkout --`) → confirm the
  three key files exist and are readable by 10001:10001 → `git pull` → `docker compose down` (not
  `stop`: the network split needs the networks recreated; never `-v`) → snapshot → create volumes →
  change owners (ownership migration before the volume migration, same stop) → migrate (`--dry-run`
  first) → `up -d` → verify (row counts, integrity, key index forward, `edge.db.hwm` beside
  `edge.db` when the node had one).
- [x] 4.3 Document the `docker volume create` step required on fresh nodes because `edge_data` is
  external.
- [x] 4.4 Document the backup: what it covers, what it excludes and why, where it writes.
- [x] 4.5 Document that `?? keys/` in `git status` is expected on a pre-#39 checkout and must not be
  cleaned up — deleting it destroys the edge signing key.

**Quality Gate:** the runbook can be followed start to finish on a clean node and on an existing node;
no step assumes a systemd unit or an update script (there are none).

## 5. Verification on the lab edges

- [x] 5.1 Run the migration on edge1 with `--dry-run`, review the plan, then for real (2026-11-30,
  at `db4e028`; pre-migration snapshot under `~/backups/sead_data-pre-volumesplit-*` with SHA256SUMS).
- [x] 5.2 Verify: row counts per table match, `integrity_check` `ok`, edge-service healthy, and the
  next signature uses an index greater than the last one before the migration (key_index identical
  before/after: max idx 303, edge key idx 249; 251 receipts; all six services healthy).
- [x] 5.3 Repeat on edge2 (2026-11-30: key_index max idx 6, edge key idx 6, 5 receipts, integrity
  ok, all six services healthy).
- [x] 5.4 Confirm `up` fails with a clear error on a node where the external volume is absent.
- [x] 5.5 Confirm the copied files keep ownership `10001:10001`, the image user — and the destination
  volume data directories too (the initial run left `_data` root-owned and sead-core/source-data
  crash-looped with "attempt to write a readonly database" until the directories were chowned; the
  script now does this itself, task 2.4).
- [x] 5.6 Confirm the gossip PeerId is unchanged across the migration (the identity key is not in
  `sead_data`, but the check costs nothing and catches an accidental volume swap). Verified on both
  edges: PeerId unchanged (identity key lives in `/var/lib/sead/gossip-keys`, outside the volumes).

**Quality Gate:** both edges migrated with matching row counts and a healthy edge-service; the
missing-volume failure mode demonstrated.

## 6. Close-out

- [x] 6.1 Record evidence: per-table row counts before/after, `integrity_check` output, the
  absent-volume error message. (Both edges, 2026-11-30: migration logs show per-table row-count
  match + integrity ok per database; key_index dumps before/after recorded in the migration notes.)
- [x] 6.2 Note the follow-up: whether backups should run on a schedule (no scheduler exists today).
