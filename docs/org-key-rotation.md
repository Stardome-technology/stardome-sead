# Org Key Rotation — Live Federation Runbook

End-to-end procedure for rotating an organization's XMSS signing key across an
already-running SEAD federation (all edges, brokers, and gossip peers). This is
the **live rotation** runbook: the org and its edges are enrolled and producing
commits, and the goal is to move them onto a fresh org key with bounded downtime
and verifiable proof that no one-time leaf was reused.

**A new org key is a new org.** The org id is derived from the org public key,
`org_id = SHAKE256(org_pk)`, and sead-core refuses a genesis where the two don't
match. So a rotation registers a **new org id**, gives every edge a **new edge
key**, and so a **new edge id**, under it, and retires the old org with its old
edges. Revoking an org key and registering the *same* key again isn't a
rotation: it is how an org [adds a
module](module-endorsement.md#the-enrolled-set-only-grows). Since
`sead_v1.4.3` that same-key genesis retires all edges of the org permanently —
the revoke cascades to the org's edge and token keys — so every edge needs new
keys, ids and authorizations after it (see the cost note in
[module-endorsement.md](module-endorsement.md)).

For the underlying primitives — `keygen`, `gen-bootstrap` command usage, the
revoke envelope format, and the first-boot index handoff — see
[bootstrap-genesis.md](bootstrap-genesis.md). This guide does not duplicate
those command tables; it fixes the **ordering**, the env/config surface, and
the verification gates.

## Order of the steps

The old and the new org have different ids, so they can be active side by side.
Commits pause only from section 3 to section 6:

1. Make each edge's new keys and sign the new org's envelopes offline
   (section 1).
2. Register the new org on every node, next to the old one (section 2).
3. Stop ingest and let the edges finish (section 3).
4. Switch the edges to their new keys and ids, and the edges, the peers and the
   brokers to the new org id (sections 4–7).
5. Verify the new org (section 8). Until here, the old org still works: to go
   back, drain again, restore the old `.env` values, which name the old key
   files, and recreate the stack. This needs the old key files and the same
   `edge.db`, so keep both. An edge that crossed the token-key cutover during
   the rotation can't go back this way.
6. Retire the old org: revoke its edges, then its key (section 9).

> **When the old key is compromised, do section 9 first**, as soon as you can
> sign its envelopes, and don't wait for the new org's module endorsement. Then
> follow sections 1–8. The edges can't commit in between, and the commits they
> still hold are refused: their senders must send that data again under the new
> org id.
>
> Since `sead_v1.4.3`: the stolen key can still POST a new genesis on this
> node and reactivate the old org (a known limitation; a dedicated
> module-extension event is designed to remove it, but is not implemented and
> has no announced release). After revoking, check
> `GET /orgs/<old_org_id_hex>` on every node for unexpected reactivation.

## Which steps apply to your release

The [token-key cutover](token-key-cutover.md) (`sead_v1.4.0`) took the org key
off the edge. Follow the steps for the release **every** node of the org runs:

| Step | Before `sead_v1.4.0` | `sead_v1.4.0` and later |
|---|---|---|
| 1, 1c, 2c — make and authorize each edge's new token key | no | **yes** |
| 4 — merge `org-key-index.db` into `edge.db` | yes | **never**: it would put the org secret key on the edge |

Every other step applies to both, except where it says otherwise. When nodes
run releases on both sides of the cutover, update sead-core on every node
first, since one before `sead_v1.4.0` answers `501` to the envelope of step 2c,
then follow the right-hand column for every edge.

> **In section 5, the new keys need edge-service 1.4.2 or later.** Releases
> `v0.1.0`, 1.4.0 and 1.4.1 keep one high-water mark in `edge.db.hwm` for all
> keys. On an edge that has been in use, the old keys left it above the new
> keys' indexes, and those releases then refuse to start. 1.4.2 keeps one mark
> per key.
>
> - **On 1.4.0 or 1.4.1:** update to 1.4.2 or later before the window.
> - **Before `sead_v1.4.0`:** make the [token-key cutover](token-key-cutover.md)
>   part of this rotation, with the **new** org key. Update sead-core on every
>   node first, then follow the right-hand column, and start edge-service 1.4.2
>   or later with the new keys in section 5. Don't authorize token keys with the
>   **old** org key beforehand: the edges signed with it too, so the offline
>   `org-key-index.db` can be behind and the signature can reuse a leaf.

## When to rotate

Rotate the org key when any of these is true:

- **Compromise or suspected compromise** of the org signing key or its index state.
- **Index-state loss or rollback** of the org key. Per the `key-index-store`
  spec, index-state loss **is** a rotation event: revoke and replace, never
  resume signing from a reset index. Where that state lives depends on the
  release:
  - **`sead_v1.4.0` and later:** only in `org-key-index.db` on the offline
    laptop. Losing that file, or restoring a stale copy of it, is a rotation
    event for the org key. Losing an `edge.db` is not: it concerns that edge's
    own keys ([replace-lost-node-runbook.md](replace-lost-node-runbook.md)),
    unless the node ever ran an earlier release, whose `edge.db` may still hold
    the org key's row, secret key included.
  - **Before `sead_v1.4.0`:** also in each edge's `edge.db`. The volume holding
    it was destroyed (`docker compose down -v`), a stale `edge.db` was restored,
    or the key moved to a new deployment.
- **Planned rotation** before the XMSS leaf budget is exhausted.

## Prerequisites

- A **secure, offline laptop** with the **old (current) org key** and its index
  state, needed to retire the old org (section 9), and the **new org keypair**
  from `keygen`, whose `ID` is the new org id
  (see [bootstrap-genesis.md — Prerequisites](bootstrap-genesis.md#prerequisites)).
- A **new module endorsement** for the new org. It signs the org id, the org
  public key and the validity window, so the old org's can't be reused, and the
  module must be present to sign. The old org's enrolled modules don't carry
  over: get one from **every** module that will attest for the new org
  ([module-endorsement.md](module-endorsement.md)).
- The `gen-bootstrap` Docker image (or a local build that supports
  `--key-index-db`); from `sead_v1.4.0` on, one with the
  `token-signing-key-authorization` subcommand.
- The `keygen` image, on the offline laptop and, from `sead_v1.4.0` on, on each
  edge host.
- The gateway URL and `SEAD_AUTH_SECRET` (Bearer) of **every** node that holds
  the org's events: its own nodes, each peer that observes it, and the **IPFS
  node** that verifies its pin tokens. The IPFS node's gateway answers only on
  its own host, over plain HTTP and without a Bearer token
  ([stardome-ipfs](https://github.com/Stardome-technology/stardome-ipfs#revoking--rotating-an-org-key)).
- The operators of the peers that observe the org, who must change their `.env`,
  and of its brokers.
- The list of the hosts that run an edge of this org, each with its **old** edge
  id. Section 1 adds each one's new edge id.
- Every **active** edge authorization of the old org, read on **each** node,
  which section 9 needs to revoke the old edges:

  ```bash
  MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_core_data)"
  sudo sqlite3 -readonly "$MP/sead.db" \
    "SELECT lower(hex(edge_id)), lower(hex(source_event_id)) FROM edge_keys
     WHERE org_id = X'<old_org_id_hex>' AND revoke_time IS NULL;"
  # one line per active edge: <old_edge_id_hex>|<old_edge_authorization_event_id_64hex>
  ```

  Compare it with your own list. Section 9 revokes every edge it shows, also
  one you don't recognize; section 1 makes new keys only for the hosts you keep.
- **Before `sead_v1.4.0`:** the location of each edge's `edge.db`: the
  `edge_data` volume (`stardome-sead_edge_data`). On a node that ran
  `scripts/migrate_volumes.sh`, the old shared `sead_data` volume holds only a
  frozen copy, renamed `edge.db.migrated`; never read or merge into it.
- A chosen rotation window, for sections 3–6. Do section 1 and post section 2
  **before** it. A node that is to join the org's federation joins before it
  too (see the end of section 9).

### What changes and what stays

- **Each edge gets a new edge key, and so a new edge id**, and from
  `sead_v1.4.0` on a new token key. The old edge ids stay with the old org, and
  section 9 revokes them.
- **Each host keeps its `edge.db`**, on the same `edge_data` volume. Don't
  delete or empty it. Each key has its own row there, so the new keys start
  their own signer state beside the old ones; going back needs the old edge
  key's row, and section 9 may need the old org key's. Artifacts not pinned yet
  are in it too.
- **Each host keeps its gossip identity**, and so its PeerId.
- **Published data stays under the old org id.** It isn't moved or signed again.
- **A replication endpoint catalog is signed by the org key**, so an org that
  publishes one needs a new one under the new org id. Before `sead_v1.4.0`
  edge-service signs it by itself. From `sead_v1.4.0` on, sign it on the offline
  laptop with `gen-catalog`, with the new org key and section 1's
  `--key-index-db`, and POST it to every node as in section 2, after 2a.
  From `sead_v1.4.3` on, `gen-catalog` is also published as the
  `ghcr.io/stardome-technology/stardome-sead/gen-catalog:1.4.3` tool image
  (multi-arch), so no source build is needed:

  ```bash
  docker run --rm -v "$(pwd):/data" \
    ghcr.io/stardome-technology/stardome-sead/gen-catalog:1.4.3 \
    --org-id <new_org_id_hex> \
    --org-signing-key <new_org_secret_key_hex> \
    --org-public-key <new_org_public_key_hex> \
    --key-index-db /data/org-key-index.db \
    --endpoint <node_id_hex> --address <address> \
    --out-file /data/catalog.json
  ```

  The tool flags are identical to the build-tree binary (`gen-catalog --help`);
  it writes only to your bind-mounts.

> **Secrets stay out of the repo.** Key material and per-node gateway secrets are
> referenced by name only. Never paste XMSS secret keys into tickets, chats, or
> git.

---

## 1. New edge keys and owner-side bootstrap of the new org

### Make each edge's new keys

For **each** edge host you keep, make a new edge key on the **offline laptop**:

```bash
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --label edge --oid 0x12
```

Its `ID` is the **new edge id**: check that it differs from the host's old one.
Save `ID`, `PUBLIC_KEY` and `SECRET_KEY` as
[Step 1 — Generate keys](../README.md#step-1--generate-keys) describes.

**`sead_v1.4.0` and later only:** make a new token key on **that edge host**,
with the same command and `--label token`. Its `SECRET_KEY` never leaves the
host; take only its `PUBLIC_KEY` to the offline laptop, for step 1c, and check
that it differs from the new edge key's.

On the host, write the new keys to files as
[Key files](../README.md#key-files) describes, with the same owner and mode, but
under **new names**, such as `keys/edge_signing_key_new.hex`,
`keys/token_signing_key_new.hex` and `keys/token_public_key_new.hex`. Don't
overwrite the old files: the running edge-service uses them until section 5, and
going back needs them.

### Sign the envelopes

All signing in this section happens on the offline laptop, in a **new, empty
directory**, so that the new key's `org-key-index.db` isn't mixed up with the
old key's. Every `gen-bootstrap` run for the **new** org key shares **one**
`--key-index-db` file (`org-key-index.db`) and runs **serialized** — never two
`gen-bootstrap` runs concurrently on the same org key (SQLite transactions do
not make load→sign→save atomic across processes; concurrent runs can reuse a
leaf).

```bash
# 1a. New org genesis (signs at leaf 0, persists {index, sk} to the shared DB).
#     Repeat --attestation-file for each module. The window must be the one the
#     modules endorsed.
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <new_org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --attestation-file /data/endorse_att.bin \
  --not-before <unix_epoch_sec> --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/new_genesis.hex
# Capture the printed "org_genesis event_id: <64-hex>" → NEW_GENESIS_EVENT_ID

# 1b. Edge authorization for EACH new edge (one leaf per run)
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-authorization \
  --org-id <new_org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --genesis-event-id "$NEW_GENESIS_EVENT_ID" \
  --edge-id <new_edge_id_hex> --edge-pk <new_edge_pk_hex> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/edge_auth_<new_edge_id_hex>.hex

# 1c. sead_v1.4.0 and later only: authorize EACH new edge's new token key (one
#     leaf per run).
#     gen-bootstrap doesn't print 1b's event_id: it is characters 27 to 90 of
#     the envelope's hex, after a fixed prefix.
cut -c1-26 edge_auth_<new_edge_id_hex>.hex    # must print a50165312e312e32020a035820
EDGE_AUTH_EVENT_ID="$(cut -c27-90 edge_auth_<new_edge_id_hex>.hex)"
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap token-signing-key-authorization \
  --org-id <new_org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --edge-id <new_edge_id_hex> \
  --token-public-key <new_token_pk_hex> \
  --edge-authorization-event-id "$EDGE_AUTH_EVENT_ID" \
  --not-before "$(date +%s)" --not-after 0 \
  --key-index-db /data/org-key-index.db \
  --out-file /data/token_auth_<new_edge_id_hex>.hex
# Capture the printed "token_signing_key_authorization event_id: <64-hex>"
```

`token-signing-key-authorization` has no defaults for `--not-before` and
`--not-after`; `0` means no expiry.

Full flag semantics: [bootstrap-genesis.md — Steps 1–2](bootstrap-genesis.md#step-1-register-an-organization-orggenesis).

> **Never run `gen-bootstrap` without `--key-index-db`** when signing more than
> one envelope with the same key: each storeless run starts at the leaf index
> embedded in the SK hex and reuses a WOTS+ one-time leaf, which leaks the key.
> The tool prints a stderr warning when you do — treat it as a stop signal.

Keep `org-key-index.db`. From `sead_v1.4.0` on it stays on the offline laptop,
which keeps signing from it; never copy it to an edge. Before `sead_v1.4.0` it
is also the handoff artifact for step 4.

## 2. Register the new org on every node

POST the envelopes generated in step 1 to **every** node of the prerequisites,
the IPFS node included, in the order 2a to 2c (the envelope bytes — and
therefore the `event_id`s — are identical on every node). The old org stays
active and its edges go on committing with their old keys. Go on to the next
step only when every reply to the current one says `"status":"accepted"`.

```bash
# 2a. New org genesis — every node
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat new_genesis.hex)\"}"
done
# Expected: {"event_type":1,"event_type_name":"org_genesis","status":"accepted"}

# 2b. Edge authorization — every node, every new edge
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat edge_auth_<new_edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":10,"event_type_name":"edge_authorization","status":"accepted"}

# 2c. sead_v1.4.0 and later only: token-key authorization — every node, every new edge
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat token_auth_<new_edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":12,"event_type_name":"token_signing_key_authorization","status":"accepted"}
```

Verify on **each** node:

```bash
curl -sk https://<node>:30080/orgs/<new_org_id_hex> -H "Authorization: Bearer <secret>"
# Expected: {"status":"active","org_pk_hex":"<new_org_pk_hex>"}

curl -sk https://<node>:30080/edges/<new_org_id_hex>/<new_edge_id_hex> -H "Authorization: Bearer <secret>"
# Expected: {"status":"authorized","edge_pk_hex":"<new_edge_pk_hex>"}

# sead_v1.4.0 and later only:
curl -sk https://<node>:30080/events/<token_key_authorization_event_id_64hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 200, the stored event
```

## 3. Stop ingest and drain the edges

An edge stores each artifact it receives with the org id the **sender** gave,
and commits it under that id. After the switch, sead-core refuses a commit that
still carries the old org id (`ERR_ORG_BOUNDARY_VIOLATION`), and a restart drops
commits still waiting. So let each edge finish first:

1. Stop every broker and client that ingests into the org's edges.
2. On each edge, count the artifacts not committed yet, until the count stops
   falling:

   ```bash
   MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_edge_data)"
   sudo sqlite3 -readonly "$MP/edge.db" \
     "SELECT count(*), datetime(max(received_time), 'unixepoch')
      FROM receipts WHERE committed = 0;"
   ```

   It should reach `0`. Rows that an earlier restart dropped stay in the count:
   their time is older than that restart.

Pins still waiting need no drain: they are in `edge.db`, and the edge retries
them after the switch, with tokens of the new org and edge.

On `sead_v1.4.0` and later, skip section 4 and go on with section 5.

## 4. Index handoff — merge `org-key-index.db` into each edge's `edge.db`

> **⚠️ Pre-cutover releases only (before `sead_v1.4.0`).** A v1.4.0
> edge-service has no org signer and never opens an org-key row, so the
> handoff below must **not** be done: `org-key-index.db` persists the org
> key's full secret key (`{index, sk}`), the offline machine keeps signing
> with it after the cutover (token-key authorizations, revocations,
> rotations), and a copy on the edge would put the org's secret on an
> internet-facing node and fork the signer state. Keep the index DB on the
> offline machine. Everything in this section documents the pre-1.4.0 handoff.

Each edge-service must resume the **new** org key at the first leaf *after* the
bootstrap runs consumed theirs. Copy the rows of `org-key-index.db` (step 1)
into the edge's `edge.db` `key_index` table **before** restarting edge-service
with the new key.

> ⚠️ **NEVER use `edge-index-audit --seed` for an ORG key.** The audit tool
> counts only `edge_commit` events signed by the key it scans. An org key never
> signs `edge_commit`s — its consumed leaves (genesis @ 0, authorizations @ 1+,
> per-pin tokens) are invisible to the scan — so `--seed` would compute
> `max_used + 1 = 1` and seed the org signer back to **leaf 1**, causing a
> WOTS+ one-time-key **reuse** of an already-signed leaf and full key
> compromise. `edge-index-audit --seed` is for **edge** keys only. The org-key
> handoff is the row merge below.

**Fresh edge (no `edge.db` yet):** a plain copy is the whole handoff —
see [bootstrap-genesis.md — Seed the org key index](bootstrap-genesis.md).

**Existing edge.db (the rotation case):** stop the edge signer, back up, then
merge with `INSERT OR IGNORE` — the row for a `key_id` that already exists is
left untouched, so the merge can never lower or rewind an existing index:

```bash
cd ~/stardome-sead   # same compose directory as always
docker compose stop edge-service

docker run --rm \
  -v "$(docker volume inspect --format '{{ .Name }}' stardome-sead_edge_data)":/data \
  -v "$(pwd)":/boot \
  sqlite/sqlite3:3.45 /bin/sh -c '
    cp /data/edge.db /data/edge.db.bak-rotation
    sqlite3 /data/edge.db "ATTACH DATABASE '"'"'/boot/org-key-index.db'"'"' AS boot;
      INSERT OR IGNORE INTO main.key_index (key_id, idx, updated_at, sk)
        SELECT key_id, idx, updated_at, sk FROM boot.key_index;"
  '

# Confirm the new org key's row is present with idx >= 2 (leaves 0..N consumed by bootstrap):
docker run --rm -v stardome-sead_edge_data:/data sqlite/sqlite3:3.45 \
  sqlite3 /data/edge.db "SELECT key_id, idx FROM key_index;"
```

(If you run the stack with bind-mounted data instead of a named volume, run the
same two `sqlite3` statements directly against the host `edge.db` path.)

The new org key has **no** `key_index` row in a pre-rotation `edge.db`, so
`INSERT OR IGNORE` inserts the bootstrap row verbatim (full `{idx, sk}` state).
If a row for that key somehow already exists, the merge keeps the existing one —
if its `idx` is **lower** than the bootstrap row's, do **not** start edge-service:
reconcile manually (the higher index is the only safe state; see the
`key-index-store` spec's never-rewind rule).

## 5. `.env` update + service recreation

Keep a copy of the node's `.env`, then update it (per edge) to the new identity:

| Variable | New value on rotation |
|---|---|
| `EDGE_ORG_ID` | the **new org id** |
| `EDGE_ID` | the **new edge id** of this host |
| `EDGE_SIGNING_KEY_FILE` | the **new** edge key's file |
| `EDGE_TOKEN_SIGNING_KEY_FILE` / `EDGE_TOKEN_PUBLIC_KEY_FILE` | `sead_v1.4.0` and later only: the **new** token key's files |
| `EDGE_ORG_SIGNING_KEY_FILE` / `EDGE_ORG_PUBLIC_KEY_FILE` | before `sead_v1.4.0` only: the new org key's files |
| `EDGE_AUTHORIZATION_EVENT_ID` | leave empty (auto-resolved from sead-core) or set to the new `edge_authorization` event id; with the old one, sead-core refuses every commit |
| `GOSSIP_ORG_ID` | the **new org id** |
| `GOSSIP_OBSERVE_ORGS` | **add the old org id**, so that the last commits under it still reach the peers; remove it after section 9 |
| `GOSSIP_BOOTSTRAP` | unchanged (transport PeerIDs are not org identity) |
| `OBSERVER_ORG_ID` (explorer) | the **new org id** |

Then recreate the stack **in full**:

```bash
cd ~/stardome-sead
docker compose up -d --force-recreate
```

> **Do not recreate `edge-service` alone.** `gateway`, `gossip-node`, and the
> explorer also consume the rotated identity vars (`EDGE_*`, `GOSSIP_*`,
> `OBSERVER_ORG_ID`). `docker compose up -d edge-service` leaves every other
> container running with the **old** env — a gossip-node left on the old
> `GOSSIP_ORG_ID`/`GOSSIP_OBSERVE_ORGS` silently stops cross-edge replication
> of the new org's events, with **no error surfaced**.

> Recreate with the same `GOSSIP_IDENTITY_DIR` as before, an absolute path
> (default `/var/lib/sead/gossip-keys`): gossip-node reads its libp2p identity
> key from there, and a directory without it makes gossip-node generate a new
> key, which changes the PeerId and breaks every published `GOSSIP_BOOTSTRAP`
> entry ([README — Gossip identity key](../README.md#gossip-identity-key)).

Recreate the gossip nodes with the stagger described in section 7.

## 6. Broker / peer config

- **Every peer that observes the org** adds the new org id to its
  `GOSSIP_OBSERVE_ORGS`, keeps the old one until section 9 is done, and
  recreates gossip-node (`docker compose up -d gossip-node`), staggered as in
  section 7. A peer that doesn't never receives the new org's commits, and no
  error says so.
- **Broker `EDGE_ORG_ID`** must be the new org id on every broker of the org.
  Change it, and recreate the broker, **before** you start ingest again: an
  edge accepts an artifact sent with the old org id, but can't commit it.
- **`SEAD_AUTH_SECRET` is per-edge.** Each node's gateway enforces its own
  shared secret; each broker must present the secret of **its own** edge. If
  the rotation is also an opportunity to refresh them: generate a fresh
  `openssl rand -hex 32` per edge, set it in that node's `.env` (gateway) **and**
  the broker's env, then recreate both. Never reuse one secret across edges.
- **Old-key tokens die with the old org.** A token signed by the old org key,
  such as a pre-generated `gen-token` string, is rejected once section 9 lands:
  replace it before then. The gateway compares `GATEWAY_EDGE_TOKENS` and
  `GATEWAY_PEER_TOKEN` as plain strings, so the rotation doesn't invalidate
  them: replace any value that came from the old key yourself, on both ends.

## 7. Gossip restart guidance (stagger ~15 s)

When both ends of the mesh are recreated close together, the second dialer can
get stuck in libp2p **dial backoff** against a peer that was briefly down:
`topic peers=0` with no further retries, and the mesh silently stops sharing
frontiers. Avoid it by staggering:

```bash
# Node A
docker compose restart gossip-node
sleep 15
# Node B
docker compose restart gossip-node
```

Wait **~15 s** between ends (longer than one gossip heartbeat,
`GOSSIP_HEARTBEAT_SEC=10`) so the restarted peer has re-announced its frontier
before the next end dials it.

Verify on **both** nodes:

```bash
docker logs --since 5m "$(docker compose ps -q gossip-node)" 2>&1 | grep "topic peers"
# Expected: "published frontier for org <org_id> (N heads, topic peers=1)"
# — topic peers=1 on each observed org topic for a two-edge mesh (>0 generally).
```

`topic peers=0` persisting after a staggered restart is a transport problem
(check `GOSSIP_BOOTSTRAP` multiaddrs, `GOSSIP_ADVERTISE`, port 31002 reachability)
— not an authority problem; do not re-sign anything to "fix" it.

## 8. Verification

Run all gates on **every** edge before retiring the old org:

1. **Org + edge status** (section 2 checks) show the **new** org active, with
   the new `org_pk_hex`, and every new edge id authorized under it.

2. **The new authority took.** Use the check for your release.

   **`sead_v1.4.0` and later** — on every node, each new edge has one active
   authorization and one active token key under the new org:

   ```bash
   MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_core_data)"
   for t in edge_keys token_keys; do
     echo "$t"
     sudo sqlite3 -readonly "$MP/sead.db" \
       "SELECT lower(hex(edge_id)), lower(hex(source_event_id)) FROM $t
        WHERE org_id = X'<new_org_id_hex>' AND revoke_time IS NULL;"
   done
   ```

   The edge ids must be the new ones, and the event ids those of steps 1b and
   1c. Don't look for the new org key in `edge.db`: it must not be there.

   **Before `sead_v1.4.0`** — leaf ≥ 2 proof, the org-key handoff actually took:

   ```bash
   docker run --rm -v stardome-sead_edge_data:/data sqlite/sqlite3:3.45 \
     sqlite3 /data/edge.db "SELECT key_id, idx FROM key_index;"
   ```

   The **new org key's** row must read `idx >= 2`: leaves 0 and 1 were consumed
   by `org-genesis` and the first `edge-authorization`, and edge-service resumed
   past them (its first per-pin token lands at leaf ≥ 2). A row at `idx` 0 or 1
   means the merge did not take — **stop edge-service**, redo section 4; do not
   let it sign.

3. **Live commit flow** — start ingest again, trigger (or wait for) one
   `edge_commit` on the edge and confirm it is accepted by sead-core **under the
   new org id and the new edge id** and pinned. The **new** edge key signs the
   commit. The per-pin token is signed by the edge's **new token key** on
   `sead_v1.4.0` and later, and by the **new** org key before it.

4. **Cross-edge explorer check** — open each edge's explorer and confirm it
   shows the **peer edge's new commits** for the new org (identical head sets on
   both explorers, matching the `topic peers=1` from section 7). Replication
   that stopped with the old org id but resumes only locally means a gossip-node
   kept stale `GOSSIP_*` env — go back to section 5.

## 9. Retire the old org

The old org stays active until its own key revokes it. Revoking the org key
alone isn't enough: its edge authorizations and token keys stay active. Only the
old key can revoke them, and only **before** its own revocation. So each old edge
is revoked first (9a), and the org key last (9b). Revoke only **old** edge ids,
from the prerequisites' list, never one made in section 1.

**Wait until every node has the old org's data.** A node refuses a commit of a
revoked edge, so one that lacks some of the old org's commits can't get them
afterwards. On each node, the old org's heads must be the same:

```bash
curl -sk "https://<node>:30080/frontier?org_id=<old_org_id_hex>" \
  -H "Authorization: Bearer <secret>" | jq -r '.heads[].event_id' | sort
```

Skip this wait when the old key is compromised.

> **Belt and suspenders:** even after the heads match, a node can still be
> missing an old-org event that never gossiped (a revocation posted to only
> some nodes, an old edge authorization accepted late). Before signing, spot
> check each node directly: `GET /edges/<old_org_id_hex>/<old_edge_id_hex>`
> must answer `"status":"authorized"` for **every** old edge on **every**
> node of the prerequisites. A node that answers 404/`unauthorized` for an
> edge you still intend to revoke 9a has already seen a revocation — do not
> re-revoke it there (see *9a answers `ERR_ORG_NOT_ACTIVE`* below); a node
> missing the edge's *authorization* never got it and will refuse the
> revocation — fix replication before the window opens.

### Find an unused leaf of the old key

Every signature below takes an unused leaf of the **old** key, so it needs that
key's latest index state. `gen-bootstrap` reads it from the old key's
`org-key-index.db`:

- **No edge of the org ever ran a release before `sead_v1.4.0`:** the offline
  laptop's `org-key-index.db` is up to date. Use that file itself, not a copy.
- **Some edge did:** that edge signed with the org key too, and kept its own
  index in `edge.db`. With section 5 done on every edge, or with edge-service
  stopped on every edge when you retire first, read the index on **each** edge
  and in the offline file. The org key's `key_id` is the org id:

  ```bash
  MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_edge_data)"
  sudo sqlite3 -readonly "$MP/edge.db" \
    "SELECT idx FROM key_index WHERE key_id = '<old_org_id_hex>';"
  ```

  The **highest** `idx` is past every leaf used. When it is the offline file's,
  use that file. When it is an edge's, export that row on that edge, take the
  file to the offline laptop as the old key's `org-key-index.db`, and delete it
  from the edge. It holds the old org's **secret key**:

  ```bash
  (umask 077; sudo sqlite3 "$MP/edge.db" "
    ATTACH DATABASE 'old-org-key-index.db' AS old;
    CREATE TABLE old.key_index(key_id TEXT PRIMARY KEY, idx INTEGER NOT NULL,
      updated_at TEXT NOT NULL DEFAULT (datetime('now')), sk BLOB);
    INSERT INTO old.key_index (key_id, idx, updated_at, sk)
      SELECT key_id, idx, updated_at, sk FROM main.key_index
      WHERE key_id = '<old_org_id_hex>';")
  ```

- **The state is lost:** the offline file or the `edge.db` of an edge that
  signed with the org key is gone or was restored from a backup. Any signature
  may then reuse a leaf. **Skip 9a and sign only 9b**, with the file you have
  or, with none, a new one that `--key-index-db` creates, then sign nothing else
  with the old key. The old org's edges stay authorized under the old org id,
  and nothing can revoke them later. Signing 9b while the index is in doubt is
  an accepted risk.

  **Accepted risk, stated plainly (9b with a lost index):** reusing a leaf
  makes a *forgery* possible for anyone who holds the old key's public tree —
  an attacker with the old `org_pk` could craft a second envelope at that
  leaf. Two facts bound the risk: the old key is being retired anyway, and
  since `sead_v1.4.3` the 9b revocation cascades to every edge and token key
  of the old org, so a forged *edge* event under the old org id can only
  affect data nobody accepts after 9b lands (the old org id is inactive on
  every node that saw it). What it does **not** protect: a forged event
  accepted *before* 9b replicates, or on a node that never sees 9b — post 9b
  to every node, the IPFS node included, and verify per node below. If the
  lost index belonged to a key still in use elsewhere, stop: that is not a
  rotation problem, it is a leaf-reuse exposure — rotate that key per its own
  runbook first.

### Sign and post the revocations

On the offline laptop, in the directory of the **old** key's `org-key-index.db`,
one run at a time:

```bash
# 9a. Revoke EACH active OLD edge, as listed in the prerequisites
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-revocation \
  --org-id <old_org_id_hex> \
  --org-signing-key <old_org_secret_key_hex> \
  --org-public-key <old_org_public_key_hex> \
  --edge-id <old_edge_id_hex> \
  --auth-event-id <old_edge_authorization_event_id_64hex> \
  --reason "org key rotation" \
  --key-index-db /data/org-key-index.db \
  --out-file /data/edge_revoke_<old_edge_id_hex>.hex

# 9b. Revoke the old org key
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-key-revoke \
  --org-id <old_org_id_hex> \
  --org-signing-key <old_org_secret_key_hex> \
  --org-public-key <old_org_public_key_hex> \
  --reason "key rotation" \
  --key-index-db /data/org-key-index.db \
  --out-file /data/org_revoke.hex
```

POST them to **every** node of the prerequisites, the IPFS node included: a node
that never sees them keeps trusting the old org. Post 9b only when **every**
node has accepted **every** envelope of 9a:

```bash
# 9a — every node, every old edge
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat edge_revoke_<old_edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":11,"event_type_name":"edge_revocation","status":"accepted"}

# 9b — every node, last
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat org_revoke.hex)\"}"
done
# Expected per node:
# {"event_id":"<64-hex>","event_type":2,"event_type_name":"org_key_revoke","status":"accepted"}
```

Verify on **each** node that nothing of the old org is active, and that the new
org and its edges still are:

```bash
curl -sk https://<node>:30080/edges/<old_org_id_hex>/<old_edge_id_hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 404, "status":"unauthorized" — each old edge of 9a
curl -sk https://<node>:30080/orgs/<old_org_id_hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 404, "status":"inactive"
curl -sk https://<node>:30080/orgs/<new_org_id_hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 200, "status":"active" (when you retire first, only after section 2)
curl -sk https://<node>:30080/edges/<new_org_id_hex>/<new_edge_id_hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 200, "status":"authorized" (same exception)
```

Then remove the old org id from `GOSSIP_OBSERVE_ORGS` on every node and recreate
gossip-node, staggered as in section 7.

**A node that joins later** can't get the old org's data from the network: it
refuses every commit of a revoked edge. So a node joins **before** the rotation
window, or takes the old org's data from a data-plane backup made before the
rotation ([backup-runbook.md](backup-runbook.md)). This runbook doesn't cover it
further.

## If something fails

- **A step 2 envelope accepted on only some nodes:** re-POST it to the missing
  nodes; do not switch any edge until every node passes the section 2 checks.
- **Step 2a answers `ERR_INVALID_BODY`, "org_id must equal SHAKE256(org_pk)":**
  `--org-id` isn't the new key's `ID`. Sign step 1 again with it.
- **Step 2b answers `HELD_PENDING`:** the new genesis isn't on that node yet.
  POST 2a there, and sead-core promotes the authorization.
- **Step 2b answers `ERR_DUPLICATE_EDGE`:** the edge already has an active
  authorization under the new org. Go on when gate 2 of section 8 lists step
  1b's event id.
- **Step 2c answers `ERR_MISSING_DEPENDENCY`:** step 2b has not landed on that
  node — POST it there, then 2c.
- **edge-service finds no `edge_authorization` at start**, and waits or exits:
  step 2b has not landed on that node, `EDGE_ORG_ID` isn't the new org id, or
  `EDGE_ID` isn't the new edge id. Fix it, then
  `docker compose up -d edge-service`.
- **Commits refused with `ERR_ORG_BOUNDARY_VIOLATION`:** a broker still sends
  the old org id, or `EDGE_AUTHORIZATION_EVENT_ID` still names the old
  authorization. Fix it and recreate that service; the edge retries the refused
  commits only until it restarts, so send that data again.
- **Commits refused with `ERR_INVALID_SIGNATURE`:** `EDGE_SIGNING_KEY_FILE`
  still names the old edge key's file, or another edge's. Point it to the key
  whose `ID` is `EDGE_ID`, recreate edge-service, and send that data again.
- **Pins fail after the switch:** the new org isn't registered on the IPFS node,
  or, on `sead_v1.4.0` and later, step 2c is missing there — POST section 2
  there — or the token key files in `.env` aren't the new ones.
- **edge-service refuses to start with "high-water mark … is ahead of DB
  index":** expected with the new keys on `v0.1.0`, 1.4.0 and 1.4.1, which keep
  one mark for all keys (see
  [Which steps apply to your release](#which-steps-apply-to-your-release)).
  Don't edit or delete the mark, and don't empty `edge.db`. On 1.4.0 or 1.4.1,
  update edge-service to 1.4.2 or later. Before `sead_v1.4.0`, finish the
  [token-key cutover](token-key-cutover.md) with the new org key and 1.4.2 or
  later, which explains the old mark by the old keys' rows.
- **9a answers `ERR_ORG_NOT_ACTIVE`:** the old org key is already revoked on that
  node, so its edges can't be revoked there anymore. Don't retry 9a there —
  since `sead_v1.4.3` the org revocation already cascaded those edges (and the
  org's token keys) on that node. Check `GET /orgs/<old_org_id_hex>` on every
  node: if 9b landed anywhere, assume the cascade fired there and treat 9a as
  done for that node; if 9b has not been posted anywhere yet, a 9b arrived out
  of order — stop, find who posted it, and reconcile before continuing.
- **Leaf index looks wrong at any point:** the rotation rule applies — the key
  whose index state is in doubt is **revoked and replaced**; never resume
  signing from a reset or unverified index.

---

*These steps were checked against the source and have not been run end to end.
The 2026-11-10 rotation of both lab edges, on an earlier release, also used a
new org id and new edge ids. Primitives and envelope formats:
[bootstrap-genesis.md](bootstrap-genesis.md). VPS/mesh details:
[setup-vps.md](setup-vps.md).*
