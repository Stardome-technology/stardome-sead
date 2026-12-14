# Edge Node Rollback Runbook

This procedure takes a node back to the release it ran before an
[update to a release](update-runbook.md#update-to-a-release), and, when
needed, restores the databases from the snapshots that update took first. Use
it when, after the update, a service doesn't turn healthy within 5 minutes, a
table lost rows, or the new version misbehaves.

The sequence is: **find the update's backup and name the release → check out
the pre-update commit → pull → `up -d --wait` → verify → restore the
snapshots, only when needed.**

> **Scope.** This covers going back to the previous release within the same
> release line, where the node's `.env`, keys and Compose services stay as
> they are.
>
> **A rollback never crosses the
> [token-key cutover](token-key-cutover.md).** Past the cutover, the earliest
> release a node may go back to depends on when its edge was enrolled:
>
> | Node | Rolls back only to |
> |------|--------------------|
> | its edge was enrolled before the cutover, on a release before `1.4.0` | `1.4.2` or later |
> | first installed at `1.4.0` or later | `1.4.0` or later |
>
> - **Why `1.4.2`.** edge-service `1.4.0` and `1.4.1` check the single
>   high-water mark in `edge.db.hwm`, which the org key may have pushed above
>   the edge key's index before the cutover, and then refuse to start
>   ([stardome-sead#79](https://github.com/Stardome-technology/stardome-sead/issues/79)).
>   `1.4.2` keeps one mark per key but leaves `edge.db.hwm` in place, so going
>   back to `1.4.1` can bring the refusal back.
> - **No earlier release yet.** Until a release after `1.4.2` ships, a node
>   whose edge was enrolled before the cutover has no earlier release to go
>   back to.
>
> **Why never before `1.4.0`.** A `1.4.0` edge holds no org key, so older
> images can't sign; putting the org key back would reuse org-key leaves,
> since that edge's org-key index stopped at the cutover while the other edges
> advanced theirs. A `1.4.0` sead-core keeps accepting tokens signed with the
> org key until they expire, so a fleet that mixes releases works while it
> moves forward.

## Prerequisites

- The update ran as [update-runbook.md](update-runbook.md#update-to-a-release)
  describes, so its backup folder holds the snapshots, `pre-update-commit`,
  `pre-update-images` and `row-counts-before`.
- Docker with the Compose plugin, and the `sqlite3` CLI on the host.
- Commands run from the deployment clone, such as `~/stardome-sead`, with the
  compose pair `compose.yaml` + `compose.production.yaml` (`.env` sets
  `COMPOSE_FILE`, as in the README). Steps that read the Docker volume tree
  need root, so they use `sudo`.
- A node not yet enrolled keeps `GATEWAY_HEALTH_BACKENDS=sead-core,storage,source-data`
  in `.env` through the rollback, as through the update; see the note in
  [Update to a release](update-runbook.md#prerequisites).

## 1. Find the update's backup and name the release

```bash
BACKUP=/var/backups/sead/<UTC timestamp>   # the folder the update's step 1 printed
ls "$BACKUP"
cat "$BACKUP/pre-update-images"
RELEASE=1.4.1   # the release to go back to, as pre-update-images names it
grep '/stardome-sead/' "$BACKUP/pre-update-images" | grep -vF ":$RELEASE@sha256:"   # must print nothing
```

The folder must hold `pre-update-commit`, `pre-update-images`,
`row-counts-before`, `sead.db` and `sourcedata.db`, and `pin-service.db` when
pin-service had created it before the update. It never holds `edge.db`.

`pre-update-images` names each image as `X.Y.Z@sha256:<digest>`. The release to
go back to is the one its SEAD images share; the gateway has its own. Check it
against the Scope note's table before you go on: when the node may not go back
to that release, stop here.

## 2. Check out the pre-update commit

```bash
git switch --detach "$(cat "$BACKUP/pre-update-commit")"
diff <(sort "$BACKUP/pre-update-images") <(docker compose config --images | sort)
```

`diff` must print nothing: Compose now resolves the same image references, each
with its release and digest, that the node ran before the update. If
`git switch` stops on local changes, see the working-tree check in the update's
prerequisites; never `git clean`, since `keys/` holds the edge signing key.

The clone is now on a detached HEAD. The next update starts with
`git switch main`, then follows [Update to a release](update-runbook.md#update-to-a-release)
from its start.

## 3. Pull the previous release's images

```bash
docker compose pull
```

The previous images are usually still on the host; the pull fetches any that
were pruned, while the stack still runs.

## 4. Recreate the services

```bash
docker compose up -d --wait --wait-timeout 300
```

Compose recreates each service whose image changed and waits up to 5 minutes
for every service it runs to be healthy, or running for gossip-node. Use
`up -d`, never `down` first, and **never `docker compose down -v`**, which
deletes the project's volumes with their databases.

## 5. Verify

Define `row_counts` as in the update's
[step 3](update-runbook.md#3-count-every-tables-rows), then:

- **Services healthy:** `docker compose ps` shows every service the node runs
  `healthy`, and gossip-node `running`: sead-core, pin-service,
  source-data-service, the gateway and gossip-node, plus edge-service on an
  enrolled node.
- **Running the previous release:** the `diff` from step 2, run again, prints
  nothing, and `docker compose ps --format '{{.Service}} {{.Image}}'` shows
  every SEAD service on `$RELEASE`.
- **No table lost a row** against the update's starting counts:

  ```bash
  row_counts | sudo tee "$BACKUP/row-counts-rollback" >/dev/null
  diff "$BACKUP/row-counts-before" "$BACKUP/row-counts-rollback"
  awk 'NR == FNR { if ($2 != "-") before[$1 " " $2] = $3; next }
       { after[$1 " " $2] = $3 }
       END { lost = 0
             for (t in before)
               if (!(t in after) || after[t] + 0 < before[t] + 0) {
                 print "LOST: " t " " before[t] " -> " ((t in after) ? after[t] : "missing"); lost = 1 }
             if (!lost) print "no table lost a row"
             exit lost }' "$BACKUP/row-counts-before" "$BACKUP/row-counts-rollback"
  ```

  A table the newer version added through its schema migration, such as
  `token_keys` in `sead.db`, still shows in `diff` as an added line: going back
  to an older release doesn't undo a migration. That is not a loss.

When every check passes, the rollback is done, and the databases keep every
row written since the update. Restore the snapshots only when step 6 says so.

## 6. Restore the snapshots, when needed

Restore `sead.db` and `sourcedata.db`, and `pin-service.db` when `$BACKUP`
holds it, when:

- a service doesn't turn healthy on the previous release, and its logs show
  it can't use the database the newer version migrated;
- the `awk` check prints a `LOST:` line; or
- the newer version wrote data that the previous one must not keep.

Otherwise, don't restore: a restore puts each database back to the moment of
the update's backup, and **drops every row written since then** on this node.

**Never restore or copy `edge.db`**, from any source. It holds the XMSS key
index, and a stale `edge.db` reuses one-time signature indices; the backup
never holds it ([backup-runbook.md](backup-runbook.md#what-it-excludes-and-why)).

The restore follows the backup runbook's
[Restoring a covered database](backup-runbook.md#restoring-a-covered-database),
once per database, with the stack stopped:

```bash
docker compose stop
for entry in sead_core_data/sead.db sourcedata_data/sourcedata.db pin_data/pin-service.db; do
  vol=stardome-sead_${entry%%/*}; f=${entry##*/}
  [ -s "$BACKUP/$f" ] || { echo "$f: not in the backup, skipped"; continue; }
  MP="$(docker volume inspect -f '{{ .Mountpoint }}' "$vol")"
  sudo rm -f "$MP/$f-wal" "$MP/$f-shm"      # stale sidecars don't match the snapshot
  sudo cp "$BACKUP/$f" "$MP/$f"
  sudo chown 10001:10001 "$MP/$f"           # the image user, scripts/image-user.env
  echo "$f: $(sudo sqlite3 "$MP/$f" 'PRAGMA integrity_check;')"   # expect: ok
done
docker compose up -d --wait --wait-timeout 300
```

The sidecars go before the copy, since SQLite would otherwise apply an old
`-wal` to the restored file. Check a database only after copying it into its
volume, as above, not in `$BACKUP`: the snapshots are in WAL mode, so opening
one there, even read-only, leaves `-wal` and `-shm` files beside it. Then verify as in step 5, writing
`row-counts-rollback` again: every table from `row-counts-before` is back, and
a table the newer version added is gone with its migration.
