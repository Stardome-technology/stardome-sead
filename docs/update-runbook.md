# Edge Node Update Runbook

This runbook holds two procedures for an **already-deployed edge node**.
Which one a node follows depends on its volumes:

- **[Update to a release](#update-to-a-release):** the routine update, for a
  node whose databases are on the per-service volumes (`sead_core_data`,
  `edge_data`, `pin_data`, `sourcedata_data`). The stack keeps running until
  the last step, which recreates only the services whose image changed. To go
  back to the previous release afterwards, follow
  [rollback-runbook.md](rollback-runbook.md).
- **[One-off: shared volume → per-service volumes](#one-off-shared-volume--per-service-volumes):**
  a node still on the old shared `stardome-sead_sead_data` volume follows
  this once, instead of the routine update. Afterwards, it follows the
  routine update.

To tell which applies, run `docker volume ls --filter name=stardome-sead_`. A
node that lists `stardome-sead_sead_core_data`, `stardome-sead_pin_data` and
`stardome-sead_sourcedata_data` is on the per-service volumes. A node that
lists only `stardome-sead_sead_data` still needs the one-off migration.

> **Crossing the token-key cutover?** An update that moves edge-service from
> a release before `sead_v1.4.0` to `1.4.0` or later has its own steps, which
> neither procedure covers alone: see
> [Across the token-key cutover](#across-the-token-key-cutover-sead_v140)
> before you start.

## Update to a release

`compose.production.yaml` pins every image as `X.Y.Z@sha256:<digest>`: the
release, and the digest that release's tag names
([image-tags.md](image-tags.md#what-a-node-pins)). A node runs the same build
until a new commit pins another release. This procedure moves a node to the
release you name, which a newer commit of this repository pins, and checks that
no database lost a row. It doesn't stop the stack first: `docker compose up -d`
recreates only the services whose image or configuration changed.

The **release** here is the one the five SEAD images share: sead-core,
edge-service, pin-service, source-data-service and gossip-node. The gateway has
its own releases, so its version differs; the same commit pins it too.

The sequence is: **name the release → backup → record the starting point →
count rows → pull → `up -d --wait` → verify.**

### Prerequisites

- Docker with the Compose plugin, and the `sqlite3` CLI on the host.
- Commands run from the deployment clone, such as `~/stardome-sead`, with the
  compose pair `compose.yaml` + `compose.production.yaml` (`.env` sets
  `COMPOSE_FILE`, as in the README). Steps that read the Docker volume tree
  need root, so they use `sudo`.
- The node is on the per-service volumes. `scripts/backup_databases.sh`
  refuses to run otherwise, and the node follows the one-off migration
  instead.
- The working tree is clean before the pull: step 1 of the one-off migration,
  [Verify the working tree before pulling](#1-verify-the-working-tree-before-pulling),
  explains the stale dirty flag that nodes may carry on the compose files, and
  how to clear it.

> **Node not yet enrolled?** Until enrollment, edge-service doesn't run, and
> the gateway reports `degraded`. On gateway `0.1.0`, `/app/gateway healthcheck`
> fails on `degraded`, so the gateway turns unhealthy, `up -d --wait` fails, and
> gossip-node, which waits for a healthy gateway, never starts. A node not yet
> enrolled therefore keeps edge-service out of the backends the gateway
> checks, with this line in `.env`:
>
> ```bash
> GATEWAY_HEALTH_BACKENDS=sead-core,storage,source-data
> ```
>
> Keep the line through the update. Remove it once the node is enrolled and
> edge-service runs, so the gateway checks edge-service again.

### Name the release

Set the release to update to, such as `1.4.2`, in the shell you use for the
rest of the procedure, and list the releases the node runs now:

```bash
RELEASE=1.4.2   # the release to update to
grep 'image:' compose.production.yaml
```

Don't update any node to `1.4.0` or `1.4.1`: both are deprecated, since their
edge-service can refuse to start
([Do not install 1.4.0 or 1.4.1](token-key-cutover.md#do-not-install-140-or-141)).
Name `1.4.2` or later.

When edge-service moves from a release before `1.4.0` to `1.4.2` or later,
follow [Across the token-key cutover](#across-the-token-key-cutover-sead_v140)
too.

### 1. Back up the databases

```bash
sudo scripts/backup_databases.sh --dry-run   # pre-flight + plan, writes nothing
sudo scripts/backup_databases.sh
```

The script snapshots `sead.db`, `sourcedata.db` and `pin-service.db` while the
stack runs, verifies each copy, and prints its destination,
`/var/backups/sead/<UTC timestamp>` by default
([backup-runbook.md](backup-runbook.md)). It never copies `edge.db`. On a
node that has never pinned, it skips `pin-service.db`, which pin-service
creates on its first pin, and says so. Keep the
destination in a variable: the next steps write beside the snapshots, so one
folder holds everything this update needs to roll back from.

```bash
BACKUP=/var/backups/sead/<UTC timestamp>   # the destination the script printed
```

### 2. Record the starting point

Record the commit and the image references the node runs before the update:

```bash
git rev-parse HEAD | sudo tee "$BACKUP/pre-update-commit"
docker compose config --images | sudo tee "$BACKUP/pre-update-images"
```

After the update, `$BACKUP` holds:

| File | Holds |
|------|-------|
| `sead.db`, `sourcedata.db`, `pin-service.db` | the pre-update snapshots, from step 1; `pin-service.db` once pin-service has created it |
| `pre-update-commit` | the commit the node ran before the update |
| `pre-update-images` | the image references that commit pins, each with its release and digest |
| `row-counts-before`, `row-counts-after` | each table's row count before and after, from steps 3 and 6 |

### 3. Count every table's rows

Define this function in the shell for the rest of the procedure. It prints one
line per table, `<database> <table> <rows>`, for each of the four databases,
`edge.db` included, and opens each one read-only:

```bash
row_counts() {
  for entry in sead_core_data/sead.db edge_data/edge.db pin_data/pin-service.db sourcedata_data/sourcedata.db; do
    vol=stardome-sead_${entry%%/*}; f=${entry##*/}
    db="$(docker volume inspect -f '{{ .Mountpoint }}' "$vol")/$f"
    if ! sudo test -s "$db"; then echo "$f - absent"; continue; fi
    for t in $(sudo sqlite3 -readonly "$db" "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"); do
      echo "$f $t $(sudo sqlite3 -readonly "$db" "SELECT count(*) FROM \"$t\";")"
    done
  done
}
row_counts | sudo tee "$BACKUP/row-counts-before"
```

A node not yet enrolled has no `edge.db`, and prints `edge.db - absent`.

### 4. Pull the new commit and its images

```bash
git pull --ff-only
git diff "$(cat "$BACKUP/pre-update-commit")" -- compose.production.yaml   # the releases and digests that change
grep 'image:.*/stardome-sead/' compose.production.yaml | grep -vF ":$RELEASE@sha256:"   # must print nothing
docker compose pull
```

The last `grep` prints each SEAD image the new commit pins at another release
than `$RELEASE`. When it prints a line, stop before the `docker compose pull`:
the node would move to a release you didn't name.

The `docker compose pull` fetches the release's images while the stack still
runs, so a registry or network failure shows here, before any service
restarts. If `git pull` stops on local changes, go back to the working-tree
check in the prerequisites; never `git clean`, since `keys/` holds the edge
signing key.

### 5. Recreate the services

```bash
docker compose up -d --wait --wait-timeout 300
```

Compose recreates each service whose image changed, in dependency order, and
waits up to 5 minutes for every service it runs to be healthy, or running for
gossip-node, which has no health check. It exits non-zero when one isn't. Use
`up -d`, never `down` first: no step here needs the stack's networks or
containers removed, and **never `docker compose down -v`**, which deletes the
project's volumes with their databases.

### 6. Verify

- **Services healthy:** `docker compose ps` shows every service the node runs
  `healthy`, and gossip-node `running`: sead-core, pin-service,
  source-data-service, the gateway and gossip-node, plus edge-service on an
  enrolled node.
- **Running the release:** `docker compose ps --format '{{.Service}} {{.Image}}'`
  shows every SEAD service on `$RELEASE`, with the digest
  `compose.production.yaml` now pins.
- **No table lost a row:**

  ```bash
  row_counts | sudo tee "$BACKUP/row-counts-after" >/dev/null
  diff "$BACKUP/row-counts-before" "$BACKUP/row-counts-after"
  awk 'NR == FNR { if ($2 != "-") before[$1 " " $2] = $3; next }
       { after[$1 " " $2] = $3 }
       END { lost = 0
             for (t in before)
               if (!(t in after) || after[t] + 0 < before[t] + 0) {
                 print "LOST: " t " " before[t] " -> " ((t in after) ? after[t] : "missing"); lost = 1 }
             if (!lost) print "no table lost a row"
             exit lost }' "$BACKUP/row-counts-before" "$BACKUP/row-counts-after"
  ```

  `diff` shows every change; the `awk` check fails only on a loss. On a node
  that took no writes during the update, every table from before has the
  same count after. Two differences are expected and not a loss: a node that
  kept taking events shows more rows, and a new version may add tables
  through its schema migration, which `diff` shows as added lines, such as
  `token_keys` in `sead.db`, which sead-core creates from `1.4.0` on, or
  `cid_mappings` in `pin-service.db`, where `pin-service.db - absent` stood
  before. A `LOST:` line, for a table with fewer rows or one that is gone,
  means the update lost data: stop, and don't take further writes until it is
  understood.

  The update reads `edge.db` but never writes or copies it, so its row counts
  and its key index carry on as before.

If a service doesn't turn healthy within 5 minutes, or a table lost rows, the
pre-update commit, images and snapshots are all in `$BACKUP`: roll back to the
previous release as [rollback-runbook.md](rollback-runbook.md) describes, when
its Scope note allows that release.

## Across the token-key cutover (`sead_v1.4.0`)

From `1.4.0` on, edge-service signs auth tokens with a per-edge token key
instead of the org key, and has no org-key flags. A node whose edge-service
runs a release before `1.4.0`, with `EDGE_ORG_SIGNING_KEY_FILE` and
`EDGE_ORG_PUBLIC_KEY_FILE` in its `.env`, crosses this cutover when it moves to
release `1.4.0` or later. To tell, run `docker compose config --images`
before the pull: an edge-service tag before `1.4.0`, such as `0.1.0`, means
the update crosses it.

That update has its own steps, in the README section
[Token-key cutover (sead_v1.4.0)](token-key-cutover.md).
Follow them in their order: they set when each node's sead-core and
edge-service may move to the new release, `1.4.2` or later, and which token key
files the node's `.env` names.

- Until `.env` sets `EDGE_TOKEN_SIGNING_KEY_FILE` and
  `EDGE_TOKEN_PUBLIC_KEY_FILE`, Compose refuses the new commit's files with an
  error naming the missing variable, so the routine update stops at its
  `docker compose pull`, before any service restarts.
- The schema migration that adds the `token_keys` table to `sead.db` first
  ships in the `1.4.0` images; the `0.1.0` images don't have it. sead-core
  runs it at its first start on `1.4.0` or later, whether or not the node's
  edge has crossed the cutover yet.
- A node that has crossed the cutover never rolls back to a release before
  it, and every node rolls back only to `1.4.2` or later: see the Scope note
  in [rollback-runbook.md](rollback-runbook.md).

## One-off: shared volume → per-service volumes

Manual update procedure for an **already-deployed edge node**: it moves the
databases off the old shared `stardome-sead_sead_data` volume onto the
per-service volumes (`sead_core_data`, `edge_data`, `pin_data`,
`sourcedata_data`) described in the README
([Volumes](../README.md#volumes)).

There is **no systemd unit and no update script** on the nodes — every step
below is run by hand, in this order. The design rationale for each gate is
`openspec/changes/archive/2026-11-30-split-volume-per-service/design.md` (D1–D10).

> **Fresh node?** A node that never ran the old shared-volume layout has
> nothing to migrate: create the external `edge_data` volume
> (`docker volume create stardome-sead_edge_data`) and `docker compose up -d`.
> Steps 5–9 below do not apply.

The sequence is: **verify working tree → verify keys → pull → `down` → snapshot →
create volumes → change owners → migrate → `up -d` → verify.** The stack stays
down from step 5 to step 10, so the node is stopped once for the whole update.

### Prerequisites

- Docker + Docker Compose plugin, and the `sqlite3` CLI on the host (the
  migration script checkpoints and verifies with it).
- Commands run from the deployment clone (e.g. `~/stardome-sead`). Steps that
  read the Docker volume tree (`/var/lib/docker/volumes/...`) need root —
  prefix them with `sudo`.
- The compose pair in use is `compose.yaml` + `compose.production.yaml`
  (`.env` sets `COMPOSE_FILE`), same as the README.

### 1. Verify the working tree before pulling

Nodes carry a stale dirty flag on the compose files (`M compose.yaml`,
`M compose.production.yaml`) that is **not** local work — the content is
byte-identical to `origin/main`. Verify first, then act on what is actually
there:

```bash
git fetch origin
git diff --quiet origin/main -- compose.yaml compose.production.yaml \
  && git checkout -- compose.yaml compose.production.yaml \
  || echo "STOP: local compose differs from origin/main — inspect before pulling"
```

- Diff empty (the expected case): the `git checkout --` clears the stale flag
  with no content change and the pull will be clean.
- Diff **not** empty: someone hand-edited the compose files. Inspect
  `git diff origin/main -- compose.yaml compose.production.yaml` and
  reconcile — commit or `git stash` the real change, or deliberately discard
  it with `git checkout --`. Do not blind-stash; there is usually nothing to
  stash.

Two related facts:

- **`?? keys/` in `git status` is expected** on a pre-#39 checkout and must
  never be cleaned. `keys/` is gitignored on `origin/main`; the marker
  disappears after the pull. Deleting the directory destroys the edge signing
  key. Never run `git clean` here.
- Do **not** touch `compose.relay.yaml`; this change does not involve it.

### 2. Confirm the key files exist

The secrets prerequisite is already satisfied on deployed nodes — verify it,
do not re-create it:

```bash
ls -l keys/edge_signing_key.hex keys/token_signing_key.hex keys/token_public_key.hex
```

These are the paths the README's `.env` names. Expect mode `0400`, owned
`10001:10001` (the image user in `scripts/image-user.env`), and `.env`
pointing `EDGE_SIGNING_KEY_FILE`, `EDGE_TOKEN_SIGNING_KEY_FILE` and
`EDGE_TOKEN_PUBLIC_KEY_FILE` at those files. A node whose `.env` still names
the org key files instead hasn't crossed the token-key cutover yet: see
[Across the token-key cutover](#across-the-token-key-cutover-sead_v140).

### 3. Pull

```bash
git pull
docker compose -f compose.yaml -f compose.production.yaml pull
```

Clean after step 1. If it still conflicts, stop — step 1 missed something.

`compose.production.yaml` pins each image by digest. The `pull` fetches the
digests the new commit pins while the stack is still up, so a registry or
network failure shows here, before step 5 stops anything, and the stop lasts
only as long as the migration.

### 4. Record the pre-update edge key index

`edge.db` is key material: losing it or restoring a stale copy is a
**key-rotation event**, so the post-migration check needs a baseline. While
the stack is still up, note the last used signer indices:

```bash
sudo sqlite3 "$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_data)/edge.db" \
  'SELECT * FROM key_index;'
```

Save the output.

### 5. Stop the stack

```bash
docker compose down
```

Use `down`, not `stop`. This update also changes the stack's networks
(stardome-sead#48 splits them into `public` and an internal `backend`), and
`stop` keeps the containers and the networks they are attached to, so the old
network layout would outlive the update. `down` removes the project's
containers and networks and keeps every volume; the `up -d` in step 10
recreates them as the new Compose files declare.

**Never `docker compose down -v`** on a deployed node: `-v` deletes the
project-scoped volumes (`sead_core_data`, `pin_data`, `sourcedata_data`) with
every database in them. `edge_data` survives `-v` only because it is external,
but there is no routine operation that needs `-v`. The migration's pre-flight
requires only that no project containers are running.

### 6. Snapshot the old shared volume (backup before migrate)

`scripts/backup_databases.sh` reads the **per-service** volumes and fails
closed before the migration (a stale shared copy is not a valid backup source
once services write per-service), so the pre-migration snapshot is a manual
copy of the quiesced shared volume:

```bash
SRC=$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_data)
DEST=/var/backups/sead/pre-migration-$(date -u +%Y%m%dT%H%M%SZ)
sudo mkdir -p "$DEST" && sudo cp -a "$SRC"/. "$DEST"/
```

Copy `edge.db` **with its `-wal` and `-shm` sidecars** (the `cp -a` above does)
— the WAL can hold committed transactions larger than the main file. Treat the
snapshot as key material (mode `0400`, restricted access). After this node has
signed anything newer, **never restore `edge.db` from it** — that is a
key-rotation event, not a recovery step.

### 7. Create the destination volumes

The migration script never creates (or removes) volumes; all four
destinations must exist first:

```bash
docker volume create stardome-sead_edge_data      # external in compose — Compose will never create it
docker volume create stardome-sead_sead_core_data
docker volume create stardome-sead_pin_data
docker volume create stardome-sead_sourcedata_data
```

`docker volume create` is idempotent. Note on `stardome-sead_pin_data`: on the
lab edges it already exists as a **stale orphan** holding a 0-byte
`pin-service.db`. That is expected — the migration overwrites it with the real
database. The 0-byte file must never be used as a restore source.

### 8. Change the file owners (nodes still on images before `v0.1.0`)

When the node's files are still owned by the users of the images before
`v0.1.0` (uid `100`, or root), change their owners now, **before** the volume
migration, with the stack still down from step 5: run steps 3 to 5 of
[Moving a node to the v0.1.0 user](../README.md#moving-a-node-to-the-v010-user)
in the README. The ownership script changes owners in place on the
`sead_data` volume, where the data still is; the volume migration then copies
files the image user already owns and sets the same owner on every copy.

A node whose files `10001` already owns needs nothing here: the `--dry-run`
prints no `would chown` line, and a real run changes nothing.

### 9. Run the migration

```bash
sudo scripts/migrate_volumes.sh --dry-run   # pre-flight + plan, touches nothing
sudo scripts/migrate_volumes.sh
```

What it does (design D2–D4, D9, D10): checkpoints each WAL, copies `db` + `-wal` +
`-shm` to the per-service volume, verifies with `PRAGMA integrity_check` and
per-table row counts, copies edge-service's high-water mark `edge.db.hwm`
beside `edge.db` when the node has one, re-owns everything to the image user in
`scripts/image-user.env` (`10001:10001`) — including each destination volume's
data directory, so SQLite can create `-wal`/`-shm` beside its database — and
only then renames the old `edge.db` to `edge.db.migrated` — nothing is deleted.
It is idempotent (a second run is a no-op) and fails closed: any verification
failure, a row count it cannot read included, aborts **before** the rename with
the source volume intact.

> **Already migrated with the pre-fix script?** A node migrated before the
> destination-directory ownership existed (before PR #53) keeps root-owned
> `_data` directories: the services crash-loop with
> `attempt to write a readonly database` even though they own the database
> files. Re-running the script does not repair them — the idempotency check
> exits before the ownership step. Fix once by hand:
> `sudo chown 10001:10001 /var/lib/docker/volumes/stardome-sead_<volume>/_data`
> for each of the four destination volumes (values from
> `scripts/image-user.env`).

### 10. Start the stack

```bash
docker compose up -d
```

If `up` fails with `external volume "stardome-sead_edge_data" not found`, step
7 was skipped. That fail-loud is intended — an empty `edge.db` would make the
edge sign from index 0 and reuse spent XMSS leaves. Create the volume, never
paper over the error.

### 11. Verify

- **Services healthy:** `docker compose ps` shows the stack up and healthy
  (edge-service, sead-core, pin-service, source-data-service, gateway,
  gossip-node).
- **Databases intact** on the new volumes:

  ```bash
  for db in sead_core_data/sead.db edge_data/edge.db pin_data/pin-service.db sourcedata_data/sourcedata.db; do
      vol=${db%%/*}; f=${db##*/}
      mp=$(docker volume inspect -f '{{ .Mountpoint }}' "stardome-sead_${vol}")
      printf '%-28s ' "$db"; sudo sqlite3 "$mp/$f" 'PRAGMA integrity_check;'
  done
  ```

  Each must print `ok`. Spot-check row counts against the source (the
  migration already compared them table by table).
- **High-water mark moved with `edge.db`:** when `sead_data` holds
  `edge.db.hwm`, `edge_data` holds an identical copy beside `edge.db`. A node
  that never had one still has none; the migration doesn't create it.
- **Key index moved forward, never backward:** the first signature after the
  update must use an index **greater** than the value recorded in step 4. If
  it is equal or lower, stop the edge — that is leaf reuse, treat it as a
  rotation event (see [org-key-rotation.md](org-key-rotation.md)).
- **Old shared volume retained:** `stardome-sead_sead_data` (now holding
  `edge.db.migrated` and copies of the others) is deliberately **not**
  removed. It is the only recovery path — leave it in place until everything
  above has been verified for a while.

### 12. After the update

- **Routine backups** now use the script: `scripts/backup_databases.sh`
  checkpoints and snapshots `sead.db`, `sourcedata.db` and `pin-service.db`
  into `BACKUP_ROOT` (default `/var/backups/sead`, one timestamped
  subdirectory per run) and verifies each copy. It **excludes `edge.db` by
  construction** — restoring a stale `edge.db` is silent forgery, so no
  routine backup may contain it. Full backup documentation:
  [backup-runbook.md](backup-runbook.md).
- **Orphan cleanup (optional, manual):** per design D8 nothing automatic ever
  removes volumes. Once the migration is verified, any leftover stale volume
  (e.g. a pre-existing orphan holding only a 0-byte database) can be removed
  by hand with `docker volume rm <name>` — operator's discretion, never part
  of the runbook's required steps.

### Rollback

- **Migration aborted:** nothing was renamed; the source volume is intact. Fix
  the reported problem and re-run, or revert the compose files to the previous
  revision (`git checkout <prev> -- compose.yaml compose.production.yaml`) and
  `docker compose up -d` — the old shared layout still has everything.
- **After a successful migration:** rolling back to the old compose fails
  loudly (edge-service finds no `edge.db` in `sead_data` — it was renamed to
  `edge.db.migrated`, by design). Recovery is manual: rename
  `edge.db.migrated` back inside `sead_data`, or restore from the step-6
  snapshot — and remember that restoring any `edge.db` older than the node's
  last signature is a key-rotation event, not a rollback.
