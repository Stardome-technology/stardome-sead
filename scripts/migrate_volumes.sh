#!/usr/bin/env bash
# Migrates the shared `stardome-sead_sead_data` volume to the per-service
# volumes declared in compose.yaml (sead_core_data, edge_data, pin_data,
# sourcedata_data).
#
# Usage: scripts/migrate_volumes.sh [--dry-run]
#
#   --dry-run   print the migration plan and run all pre-flight checks,
#               without modifying anything.
#   -h, --help  show usage and exit.
#
# Design (openspec/changes/archive/2026-11-30-split-volume-per-service/design.md):
#   D2  the migration RENAMES the old edge.db, never deletes it;
#   D3  checkpoint each WAL before copying, copy db + -wal + -shm together;
#   D4  idempotent, verifies before declaring success, `--dry-run` first;
#   D8  NEVER runs `docker volume rm` or any destructive volume operation.
#       The orphan `stardome-sead_pin_data` is documented as unused and is
#       NOT removed by this script (its name is also the new pin destination
#       volume's name — see design.md D8).
#
# Safety properties:
#   - Fails closed: every pre-flight problem is a hard error with a clear
#     message; any failure during the copy phase aborts BEFORE the rename,
#     leaving the source volume intact (task 2.5).
#
# Fail-closed contract (task 2.5) — why no code path can reach the rename
# with a failed or unverified check:
#   1. `set -euo pipefail` makes any unhandled command failure fatal; every
#      check additionally uses the explicit fail() helper (exit 1 + message),
#      so every failure path exits non-zero.
#   2. main() runs the steps in strict order: preflight -> idempotency ->
#      checkpoint_copy_verify -> preserve_ownership -> rename_migrated_marker.
#      The rename is the LAST step and is only reached after checkpoint,
#      copy, integrity_check, row-count compare, chown and stat re-check have
#      all succeeded for EVERY database (each loop fails on the first bad db).
#   3. The only early `exit 0` paths are --dry-run and the idempotency no-op,
#      both before any mutation; idempotency refuses to conclude "already
#      migrated" if the source mountpoint cannot be resolved.
#   4. The EXIT trap prints the ABORT notice for any failure in the window
#      between the last pre-rename check and the rename itself; it is
#      disarmed before rename_migrated_marker so the "source left intact"
#      message is only ever printed while that is still true.
#   - This script never creates and never removes volumes. Destination
#     volumes must already exist (`docker volume create`, see the runbook).
#
# edge.db's high-water mark (edge.db.hwm) is copied beside it when present
# and stays in the source volume too; a source without one migrates without
# it. A row count that cannot be read is an error, not an empty value.
#
# Status: tasks 2.2 (checkpoint + copy + verify), 2.3 (rename marker),
# 2.4 (ownership preservation) and 2.5 (fail-closed contract, documented and
# harness-verified) are implemented. main() runs end-to-end.
set -euo pipefail

PROJECT="stardome-sead"
SRC_VOL="${PROJECT}_sead_data"
DEST_VOLS=(
  "${PROJECT}_sead_core_data"
  "${PROJECT}_edge_data"
  "${PROJECT}_pin_data"
  "${PROJECT}_sourcedata_data"
)
# Databases living in the source volume (explicit list, never a glob — D5).
DB_FILES=(sead.db edge.db pin-service.db sourcedata.db)
# Suffix of edge-service's XMSS high-water mark file, kept beside edge.db
# (<db_path>.hwm). Copied with edge.db when present; never backed up.
HWM_EXT=".hwm"
# Which destination volume each database migrates to (design.md D3/D4).
declare -A DEST_FOR=(
  [sead.db]="${PROJECT}_sead_core_data"
  [edge.db]="${PROJECT}_edge_data"
  [pin-service.db]="${PROJECT}_pin_data"
  [sourcedata.db]="${PROJECT}_sourcedata_data"
)
# Free-space heuristic: require at least this many times the source data size
# free on every destination filesystem (live state is ~10 MB today).
FREE_SPACE_MULTIPLIER=2
# Ownership of the migrated files (task 2.4).
# Owner of the files the services write: the image user that
# scripts/image-user.env declares (10001:10001 from v0.1.0), read the way
# scripts/migrate-sead-ownership.sh reads it, so a change of image user
# changes this script too. IMAGE_USER_ENV overrides the path.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_USER_ENV="${IMAGE_USER_ENV:-${SCRIPT_DIR}/image-user.env}"
[ -f "$IMAGE_USER_ENV" ] \
  || { echo "ERROR: image-user.env not found at ${IMAGE_USER_ENV} (set IMAGE_USER_ENV)" >&2; exit 1; }
OWN_UID="$(sed -n 's/^[[:space:]]*SEAD_UID=//p' "$IMAGE_USER_ENV" | tail -n1)"
OWN_GID="$(sed -n 's/^[[:space:]]*SEAD_GID=//p' "$IMAGE_USER_ENV" | tail -n1)"
case "${OWN_UID}${OWN_GID}" in
  *[!0-9]*|"") echo "ERROR: SEAD_UID/SEAD_GID missing or non-numeric in ${IMAGE_USER_ENV}" >&2; exit 1 ;;
esac

DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/migrate_volumes.sh [--dry-run]

Migrate the shared stardome-sead_sead_data volume to the per-service volumes
(sead_core_data, edge_data, pin_data, sourcedata_data).

  --dry-run   run all pre-flight checks and print the plan; modify nothing.
  -h, --help  show this help and exit.

The script never creates and never removes volumes; destination volumes must
already exist (docker volume create). See the header of this file and
openspec/changes/archive/2026-11-30-split-volume-per-service/design.md for the safety rules.
EOF
}

fail() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "==> $*"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

volume_exists() { docker volume inspect "$1" >/dev/null 2>&1; }
volume_mountpoint() { docker volume inspect -f '{{ .Mountpoint }}' "$1" 2>/dev/null || true; }

preflight() {
  # Tool availability (fail closed — the copy/verify phase needs both).
  command -v docker >/dev/null 2>&1 || fail "docker CLI not found; this script requires Docker"
  command -v sqlite3 >/dev/null 2>&1 || fail "sqlite3 CLI not found; the checkpoint/verify phase requires it"
  command -v cmp >/dev/null 2>&1 || fail "cmp not found; verifying the high-water mark copy requires it"

  # (a) Stack stopped: no running containers of the compose project.
  local running
  running="$(docker ps -q --filter "label=com.docker.compose.project=${PROJECT}" || true)"
  if [ -n "$running" ]; then
    fail "stack not stopped: running ${PROJECT} containers: $(echo "$running" | tr '\n' ' ')— run 'docker compose down' first (without -v!)"
  fi
  note "pre-flight: stack is stopped"

  # (b) Source volume present.
  volume_exists "$SRC_VOL" \
    || fail "source volume '${SRC_VOL}' not found; nothing to migrate (fresh node? then no migration is needed — see the update runbook)"
  local src_mp
  src_mp="$(volume_mountpoint "$SRC_VOL")"
  [ -n "$src_mp" ] || fail "cannot resolve mountpoint of '${SRC_VOL}'"
  note "pre-flight: source volume '${SRC_VOL}' present at ${src_mp}"

  # (c) Destination volumes present. They must be created beforehand
  #     (`docker volume create ...`); this script never creates or removes
  #     volumes (D8).
  local v mp
  for v in "${DEST_VOLS[@]}"; do
    volume_exists "$v" \
      || fail "destination volume '${v}' not found; create it first: docker volume create ${v}"
  done
  note "pre-flight: all destination volumes present (${DEST_VOLS[*]})"

  # (d) Free space: every destination filesystem must have at least
  #     FREE_SPACE_MULTIPLIER x the source data size available.
  local src_kb
  src_kb="$(du -sk "$src_mp" 2>/dev/null | awk '{print $1}')"
  [ -n "$src_kb" ] || fail "cannot measure size of '${SRC_VOL}' at ${src_mp} (need root to read the Docker volume tree?)"
  local need_kb=$(( src_kb * FREE_SPACE_MULTIPLIER ))
  for v in "${DEST_VOLS[@]}"; do
    mp="$(volume_mountpoint "$v")"
    [ -n "$mp" ] || fail "cannot resolve mountpoint of '${v}'"
    local avail_kb
    avail_kb="$(df -Pk "$mp" 2>/dev/null | awk 'NR==2 {print $4}')"
    [ -n "$avail_kb" ] || fail "cannot read free space of filesystem at ${mp}"
    if [ "$avail_kb" -lt "$need_kb" ]; then
      fail "insufficient free space on filesystem at ${mp}: ${avail_kb} KB available, need >= ${need_kb} KB (${FREE_SPACE_MULTIPLIER}x source size ${src_kb} KB)"
    fi
    note "pre-flight: free space ok on ${mp} (${avail_kb} KB >= ${need_kb} KB)"
  done
}

idempotency_check() {
  # D4: a second run must be a no-op. The rename marker (task 2.3) is the
  # primary signal; as a secondary signal, a source with no edge.db whose
  # edge destination already holds an edge.db also counts as migrated.
  local src_mp dest_edge
  src_mp="$(volume_mountpoint "$SRC_VOL")"
  # Fail closed: an unresolvable source mountpoint must NOT be mistaken for
  # "no edge.db here, destination has one => already migrated" (task 2.5).
  [ -n "$src_mp" ] || fail "cannot resolve mountpoint of '${SRC_VOL}' during idempotency check"
  dest_edge="$(volume_mountpoint "${PROJECT}_edge_data")"
  if [ -f "${src_mp}/edge.db.migrated" ]; then
    note "already migrated (found ${SRC_VOL}/edge.db.migrated); nothing to do"
    exit 0
  fi
  if [ ! -f "${src_mp}/edge.db" ] && [ -f "${dest_edge}/edge.db" ]; then
    note "already migrated (no edge.db in ${SRC_VOL}, edge destination populated); nothing to do"
    exit 0
  fi
}

print_plan() {
  note "migration plan (source ${SRC_VOL} -> per-service volumes):"
  echo "  checkpoint WAL + copy + verify (D3, implemented):"
  echo "    for each of ${DB_FILES[*]}:"
  echo "      PRAGMA wal_checkpoint(TRUNCATE) on the source db"
  echo "      copy <db>, <db>-wal, <db>-shm to its destination volume"
  echo "      PRAGMA integrity_check + per-table row counts on the copy"
  echo "      (a row count that cannot be read aborts the migration)"
  echo "    copy edge.db${HWM_EXT} (high-water mark) beside edge.db when present, verify it byte for byte"
  echo "  chown ${OWN_UID}:${OWN_GID} on every copied file + sidecars and on each destination volume's data directory (implemented, task 2.4)"
  echo "  rename ${SRC_VOL}/edge.db -> edge.db.migrated (implemented; D2: rename, never delete)"
  echo "  abort before the rename on any verification failure (task 2.5, D4)"
  echo "  never remove any volume (D8); orphan ${PROJECT}_pin_data is documented, not touched"
}

# ---------------------------------------------------------------------------
# Extension points (tasks 2.2-2.5). Each refuses to run until implemented so
# the skeleton can never half-migrate.
# ---------------------------------------------------------------------------

db_table_row_counts() {
  # Prints "table|count" lines for every user table in a database, and
  # returns non-zero, with an ERROR on stderr, when a count cannot be read.
  # A failed `$(sqlite3 ...)` yields an empty string, and two empty counts
  # would compare equal, so every sqlite3 exit status is checked and an
  # empty or non-numeric count is refused. The loop reads a here-string,
  # not a pipe, so a `return 1` inside it leaves this function rather than
  # a subshell; the table names are read first so that no two connections
  # to the database are open at once. Callers run this inside `$(...)`,
  # where `set -e` does not apply, and MUST check its exit status.
  local db="$1" names t n
  names="$(sqlite3 "$db" \
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;")" \
    || { echo "ERROR: listing the tables of ${db} failed" >&2; return 1; }
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    n="$(sqlite3 "$db" "SELECT COUNT(*) FROM \"${t}\";")" \
      || { echo "ERROR: counting the rows of table '${t}' in ${db} failed" >&2; return 1; }
    case "$n" in
      ''|*[!0-9]*) echo "ERROR: row count of table '${t}' in ${db} is '${n}', not a number" >&2; return 1 ;;
    esac
    printf '%s|%s\n' "$t" "$n"
  done <<<"$names"
}

checkpoint_copy_verify() {
  # Task 2.2 (D3/D4): for each database — checkpoint the WAL into the source,
  # copy db + -wal + -shm together into its destination volume, then verify
  # the copy (integrity_check + per-table row counts vs the source). Any
  # failure aborts here, BEFORE rename_migrated_marker() (task 2.5), leaving
  # the source volume intact.
  local src_mp dest_mp db ext out n src_counts dest_counts
  src_mp="$(volume_mountpoint "$SRC_VOL")"
  for db in "${DB_FILES[@]}"; do
    [ -f "${src_mp}/${db}" ] \
      || fail "database '${db}' not found in ${SRC_VOL} (${src_mp}); refusing to migrate a source that does not match the expected layout"
    dest_mp="$(volume_mountpoint "${DEST_FOR[$db]}")"
    [ -n "$dest_mp" ] || fail "cannot resolve mountpoint of '${DEST_FOR[$db]}'"
    note "migrating ${db}: ${SRC_VOL} -> ${DEST_FOR[$db]}"

    # 1. Checkpoint the WAL into the main file (D3). The stack is stopped
    #    (pre-flight), so busy must be 0; a busy reply means someone still
    #    holds the db open — do not copy under it.
    out="$(sqlite3 "${src_mp}/${db}" "PRAGMA wal_checkpoint(TRUNCATE);" 2>&1)" \
      || fail "wal_checkpoint(TRUNCATE) on ${SRC_VOL}/${db} failed: ${out}"
    if [ "${out%%|*}" != "0" ]; then
      fail "wal_checkpoint(TRUNCATE) on ${SRC_VOL}/${db} reported busy (${out}); is the stack really stopped?"
    fi

    # 2. Copy db + -wal + -shm together (D3 belt-and-braces). The checkpoint
    #    truncates -wal but it is copied anyway; -wal/-shm may be absent.
    #    Overwriting destination files is intentional: a re-run before the
    #    rename must converge, and the orphan pin_data volume holds a 0-byte
    #    pin-service.db that is meant to be replaced (D8).
    cp -f "${src_mp}/${db}" "${dest_mp}/${db}" \
      || fail "copying ${db} to ${DEST_FOR[$db]} failed"
    for ext in -wal -shm; do
      if [ -f "${src_mp}/${db}${ext}" ]; then
        cp -f "${src_mp}/${db}${ext}" "${dest_mp}/${db}${ext}" \
          || fail "copying ${db}${ext} to ${DEST_FOR[$db]} failed"
      fi
    done

    # 3. Verify the copy: integrity_check must print exactly 'ok'...
    #    (`|| true` so a non-zero sqlite3 exit lands in $out and the explicit
    #    check below reports it, instead of set -e aborting silently.)
    out="$(sqlite3 "${dest_mp}/${db}" "PRAGMA integrity_check;" 2>&1)" || true
    if [ "$out" != "ok" ]; then
      fail "integrity_check on copy ${DEST_FOR[$db]}/${db} failed: ${out}"
    fi

    # 4. ...and per-table row counts must match the source exactly. A count
    #    that cannot be read is an error, never an empty value (task 2.5).
    src_counts="$(db_table_row_counts "${src_mp}/${db}")" \
      || fail "cannot read the row counts of ${SRC_VOL}/${db}"
    dest_counts="$(db_table_row_counts "${dest_mp}/${db}")" \
      || fail "cannot read the row counts of copy ${DEST_FOR[$db]}/${db}"
    if [ "$src_counts" != "$dest_counts" ]; then
      fail "row counts differ between ${SRC_VOL}/${db} and ${DEST_FOR[$db]}/${db}:
--- source ---
${src_counts}
--- copy ---
${dest_counts}"
    fi
    n="$(printf '%s\n' "$src_counts" | grep -c . || true)"
    note "verified ${DEST_FOR[$db]}/${db}: integrity ok, ${n} table(s) row counts match"

    # 5. edge.db only: copy edge-service's XMSS high-water mark beside it.
    #    edge-service keeps the mark in <db_path>.hwm; an edge.db with
    #    signing state and no mark beside it is logged and the mark left
    #    absent, which turns off detection of a rewound edge.db. The mark is
    #    optional: a node that never wrote one migrates without it.
    if [ "$db" = "edge.db" ]; then
      if [ -f "${src_mp}/${db}${HWM_EXT}" ]; then
        cp -f "${src_mp}/${db}${HWM_EXT}" "${dest_mp}/${db}${HWM_EXT}" \
          || fail "copying ${db}${HWM_EXT} to ${DEST_FOR[$db]} failed"
        cmp -s "${src_mp}/${db}${HWM_EXT}" "${dest_mp}/${db}${HWM_EXT}" \
          || fail "copy ${DEST_FOR[$db]}/${db}${HWM_EXT} differs from ${SRC_VOL}/${db}${HWM_EXT}"
        note "copied ${db}${HWM_EXT} (high-water mark) to ${DEST_FOR[$db]}, content identical"
      else
        note "no ${db}${HWM_EXT} (high-water mark) in ${SRC_VOL}; nothing to copy"
      fi
    fi
  done
}

preserve_ownership() {
  # Task 2.4: chown every copied file to the image user (OWN_UID:OWN_GID,
  # from image-user.env), the user every service runs as — a plain copy lands with the
  # invoker's ownership (root:root when run via sudo), which the services
  # could not write. Sidecars -wal/-shm are handled alongside the main db
  # (same convention as 2.2/2.3). chown is idempotent, so re-runs before
  # the rename converge. The script already needs root to read the Docker
  # volume tree (preflight du), so a chown failure is fatal; the stat
  # re-check catches a chown that silently does nothing.
  #
  # The destination volume's data directory itself is chowned too:
  # `docker volume create` creates _data root:root 0755, and SQLite must
  # create -wal/-shm inside the directory holding its database — a service
  # running as the image user fails with "attempt to write a readonly
  # database" when the directory is root-owned, even if it owns the
  # database file (verified on both production edges, 2026-11-30).
  local dest_mp db ext f owner exts
  for db in "${DB_FILES[@]}"; do
    dest_mp="$(volume_mountpoint "${DEST_FOR[$db]}")"
    [ -n "$dest_mp" ] || fail "cannot resolve mountpoint of '${DEST_FOR[$db]}'"
    chown "${OWN_UID}:${OWN_GID}" "$dest_mp" \
      || fail "chown ${OWN_UID}:${OWN_GID} on ${DEST_FOR[$db]} data directory failed (this script must run as root)"
    owner="$(stat -c '%u:%g' "$dest_mp")"
    [ "$owner" = "${OWN_UID}:${OWN_GID}" ] \
      || fail "ownership of ${DEST_FOR[$db]} data directory is ${owner}, expected ${OWN_UID}:${OWN_GID}"
    exts=("" -wal -shm)
    [ "$db" = "edge.db" ] && exts+=("$HWM_EXT")
    for ext in "${exts[@]}"; do
      f="${dest_mp}/${db}${ext}"
      [ -e "$f" ] || continue
      chown "${OWN_UID}:${OWN_GID}" "$f" \
        || fail "chown ${OWN_UID}:${OWN_GID} on ${DEST_FOR[$db]}/${db}${ext} failed (this script must run as root)"
      owner="$(stat -c '%u:%g' "$f")"
      [ "$owner" = "${OWN_UID}:${OWN_GID}" ] \
        || fail "ownership on ${DEST_FOR[$db]}/${db}${ext} is ${owner}, expected ${OWN_UID}:${OWN_GID}"
    done
    note "ownership ${OWN_UID}:${OWN_GID} set on ${DEST_FOR[$db]}/${db} (+ sidecars present)"
  done
}

rename_migrated_marker() {
  # Task 2.3 (D2): rename ${SRC_VOL}/edge.db -> edge.db.migrated. Reaching
  # this function means checkpoint_copy_verify (and preserve_ownership)
  # already succeeded for ALL databases — checkpoint_copy_verify fails closed
  # on the first bad copy, so a rename can never follow an unverified copy.
  # Rename, never delete (D2). Ownership note (task 2.4): mv preserves
  # uid/gid, and the source edge.db is already owned by the image user in
  # production, so edge.db.migrated inherits ownership — no extra chown
  # needed here.
  local src_mp ext
  src_mp="$(volume_mountpoint "$SRC_VOL")"
  if [ ! -f "${src_mp}/edge.db" ] && [ -f "${src_mp}/edge.db.migrated" ]; then
    note "rename: edge.db already renamed (edge.db.migrated present); no-op"
    return 0
  fi
  [ -f "${src_mp}/edge.db" ] \
    || fail "cannot rename ${SRC_VOL}/edge.db: source file not found (unexpected source layout)"
  mv "${src_mp}/edge.db" "${src_mp}/edge.db.migrated" \
    || fail "renaming ${SRC_VOL}/edge.db -> edge.db.migrated failed"
  note "renamed ${SRC_VOL}/edge.db -> edge.db.migrated (D2: rename, never delete)"
  # Sidecars: the WAL was checkpointed with TRUNCATE before the copy, so
  # edge.db-wal holds no committed data and -shm is transient shared-memory
  # state. The spec names only edge.db, but a stale edge.db-wal left behind
  # would be replayed by SQLite onto any edge.db recreated in the source
  # volume later — rename them alongside (judgment call; still rename,
  # never delete).
  for ext in -wal -shm; do
    if [ -f "${src_mp}/edge.db${ext}" ]; then
      mv "${src_mp}/edge.db${ext}" "${src_mp}/edge.db${ext}.migrated" \
        || fail "renaming ${SRC_VOL}/edge.db${ext} sidecar failed"
      note "renamed ${SRC_VOL}/edge.db${ext} -> edge.db${ext}.migrated"
    fi
  done
}

main() {
  preflight
  idempotency_check

  if [ "$DRY_RUN" -eq 1 ]; then
    print_plan
    note "dry run: pre-flight passed; nothing was modified"
    exit 0
  fi

  # Task 2.5 (fail-closed abort): the rename is the LAST step; any failure
  # before it exits non-zero with the source untouched. The trap is on EXIT,
  # not ERR, because fail() exits explicitly and `exit` does not trigger the
  # ERR trap. It is disarmed BEFORE the rename so the "source left intact"
  # notice is only printed while that is still guaranteed (a failure inside
  # rename_migrated_marker has its own precise ERROR from fail()).
  trap 'echo "ABORT: failure before the rename; source volume left intact (task 2.5)" >&2' EXIT

  checkpoint_copy_verify   # task 2.2
  preserve_ownership       # task 2.4

  trap - EXIT
  rename_migrated_marker   # task 2.3 — last destructive-ish step (rename only)
  note "migration complete"
}

main "$@"
