# per-service-volumes Specification

## Purpose
Isolates the XMSS key index from the other databases so no routine operation can destroy it, and makes
a missed migration fail loudly instead of silently reusing spent key indices.

## Requirements

### Requirement: Each service has its own volume

Each service that persists a database SHALL mount a volume dedicated to it, rather than sharing one
volume with the others.

#### Scenario: Services do not share a data volume
- **WHEN** the resolved production compose configuration is inspected
- **THEN** `sead-core`, `edge-service`, `pin-service` and `source-data-service` each mount a distinct
  volume at `/data`

#### Scenario: Database files are separated
- **WHEN** the stack runs
- **THEN** `edge.db`, `sead.db`, `pin-service.db` and `sourcedata.db` each live in their own volume

### Requirement: The edge key index volume is never deleted

The volume holding `edge.db` SHALL be declared `external: true`, so Compose never creates or removes it.

#### Scenario: Missing volume stops the stack
- **WHEN** `up` runs on a node where the `edge.db` volume does not exist
- **THEN** Compose fails with an error naming the missing external volume
- **AND** edge-service does not start

#### Scenario: down -v does not remove it
- **WHEN** `docker compose down -v` is run
- **THEN** the `edge.db` volume survives

### Requirement: The migration preserves the key index

The migration from the shared volume SHALL checkpoint each database, copy the database with its WAL and
SHM files, verify the copy, and only then rename the old files.

#### Scenario: WAL contents are preserved
- **WHEN** the migration copies a database whose WAL holds committed transactions
- **THEN** the copied database contains those transactions
- **AND** a row count per table matches the source

#### Scenario: Copy is verified before success
- **WHEN** the migration finishes copying a database
- **THEN** `PRAGMA integrity_check` on the copy returns `ok`
- **AND** the migration reports failure if it does not

#### Scenario: An unreadable row count is an error
- **WHEN** a row count cannot be read — the `sqlite3` call fails, or its result is empty or not a number
- **THEN** the migration treats it as a verification failure and aborts before the rename
- **AND** it never compares two empty counts as equal

#### Scenario: The high-water mark moves with edge.db
- **WHEN** the source volume holds `edge.db.hwm`
- **THEN** the migration copies it beside `edge.db` on the edge volume, byte-identical, owned by the
  image user
- **AND** the original stays in the source volume

#### Scenario: A source without a high-water mark migrates unchanged
- **WHEN** the source volume has no `edge.db.hwm`
- **THEN** the migration succeeds without creating one

#### Scenario: Copied files and destination directories are writable by the image user
- **WHEN** the migration finishes copying
- **THEN** every copied file and each destination volume's data directory is owned by the image user
  from `scripts/image-user.env`
- **AND** services running as that user can create `-wal`/`-shm` beside their database

#### Scenario: Old files are renamed, not deleted
- **WHEN** the migration completes successfully
- **THEN** the old `edge.db` in the shared volume is renamed, not removed
- **AND** a rollback to the old compose fails because edge-service finds no `edge.db` at the expected
  path

#### Scenario: Migration is idempotent
- **WHEN** the migration is run twice
- **THEN** the second run detects the already-migrated state and makes no changes

#### Scenario: Dry run changes nothing
- **WHEN** the migration is run with `--dry-run`
- **THEN** it prints the plan and modifies no file or volume

### Requirement: The backup excludes the edge key index

The backup script SHALL back up `sead.db`, `sourcedata.db` and `pin-service.db`, and SHALL NOT back up
`edge.db`.

#### Scenario: edge.db is not in the backup
- **WHEN** the backup script runs
- **THEN** the backup contains no `edge.db` file

#### Scenario: Backup is verified
- **WHEN** each database is backed up
- **THEN** `PRAGMA integrity_check` on the backup copy returns `ok`

#### Scenario: Backup destination is outside Docker
- **WHEN** the backup completes
- **THEN** the files are written to a host directory, not a Docker volume

### Requirement: Losing the key index requires a key rotation

The documentation SHALL state that losing `edge.db`, or restoring an old copy of it, requires rotating
the edge key, and SHALL warn against `docker compose down -v`.

#### Scenario: Documentation states the consequence
- **WHEN** the volume documentation is read
- **THEN** it states that a lost or stale `edge.db` requires an edge key rotation
- **AND** it warns that `docker compose down -v` destroys data volumes

### Requirement: The update runbook verifies the working tree and stops the stack once

The update procedure SHALL begin by verifying the working tree before pulling, and SHALL stop the
stack with `docker compose down` (never `-v`) so the network changes are applied, keeping the node
down for the whole update.

#### Scenario: Local changes are handled before pull
- **WHEN** an operator follows the update runbook on a node with local compose modifications
- **THEN** the first step verifies them against `origin/main` and stops if they differ
- **AND** the pull succeeds

#### Scenario: The stack is stopped with down, never -v
- **WHEN** the runbook stops the stack
- **THEN** it uses `docker compose down`, which removes containers and networks but keeps every
  volume
- **AND** the runbook states that `down -v` is never used on a deployed node

#### Scenario: Owners change before the volume migration
- **WHEN** a node needs both the ownership migration and the volume migration
- **THEN** the ownership migration runs first, in the same stop, while the data is still on
  `sead_data`
- **AND** the volume migration runs after it, before `up`
