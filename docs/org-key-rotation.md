# Org Key Rotation — Live Federation Runbook

End-to-end procedure for rotating an organization's XMSS signing key across an
already-running SEAD federation (all edges, brokers, and gossip peers). This is
the **live rotation** runbook: the org and its edges are enrolled and producing
commits, and the goal is to move them onto a fresh org key with bounded downtime
and verifiable proof that no one-time leaf was reused.

For the underlying primitives — `keygen`, `gen-bootstrap` command usage, the
revoke envelope format, and the first-boot index handoff — see
[bootstrap-genesis.md](bootstrap-genesis.md). This guide does not duplicate
those command tables; it fixes the **ordering**, the env/config surface, and
the verification gates.

## Which steps apply to your release

The [token-key cutover](token-key-cutover.md) (`sead_v1.4.0`) took the org key
off the edge. Follow the steps for the release **every** node of the org runs:

| Step | Before `sead_v1.4.0` | `sead_v1.4.0` and later |
|---|---|---|
| 1b, 3b — revoke each edge's current authorization | no | **yes** |
| 1c, 3c — authorize each edge under the new org key | yes | yes |
| 1d, 3d — authorize each edge's token key | no | **yes** |
| 4 — merge `org-key-index.db` into `edge.db` | yes | **never**: it would put the org secret key on the edge |

Every other step applies to both, except where it says otherwise. When nodes
run releases on both sides of the cutover, finish the cutover first: a
sead-core before `sead_v1.4.0` answers `501` to the envelope of step 3d.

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

- A **secure, offline laptop** with the **old (current) org key** (needed to sign
  the revocation) and the **new org keypair** from `keygen`
  (see [bootstrap-genesis.md — Prerequisites](bootstrap-genesis.md#prerequisites)).
- The `gen-bootstrap` Docker image (or a local build that supports
  `--key-index-db`); from `sead_v1.4.0` on, one with the
  `token-signing-key-authorization` subcommand.
- The gateway URL and `SEAD_AUTH_SECRET` (Bearer) of **every** node in the
  federation.
- The list of edges under this org (org id, edge ids, edge public keys, hosts).
- **`sead_v1.4.0` and later:** each edge's **token public key** (the file
  `EDGE_TOKEN_PUBLIC_KEY_FILE` names), and every **active** edge authorization
  of the org, read on **each** node:

  ```bash
  MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_core_data)"
  sudo sqlite3 -readonly "$MP/sead.db" \
    "SELECT lower(hex(edge_id)), lower(hex(source_event_id)) FROM edge_keys
     WHERE org_id = X'<org_id_hex>' AND revoke_time IS NULL;"
  # one line per active edge: <edge_id_hex>|<edge_authorization_event_id_64hex>
  ```

  Compare it with your own list. An edge you don't recognize, or one you are
  retiring, is revoked in step 1b and not authorized again: revoking the org
  key alone leaves every edge authorization active.
- **Before `sead_v1.4.0`:** the location of each edge's `edge.db`: the
  `edge_data` volume (`stardome-sead_edge_data`). On a node that ran
  `scripts/migrate_volumes.sh`, the old shared `sead_data` volume holds only a
  frozen copy, renamed `edge.db.migrated`; never read or merge into it.
- A chosen rotation window; already-published data is unaffected by it.
  - **`sead_v1.4.0` and later:** an edge's commits and pins pause on a node from
    step 3b, which also revokes its token key, until step 3d. Sign everything in
    step 1 **before** the window, so that it lasts only as long as the POSTs.
    Tokens signed by the org key itself stop verifying at step 2 (see section 6).
  - **Before `sead_v1.4.0`:** between step 2 (revoke) and step 5 (service
    recreation) the edges cannot sign with the org key — commits and pins pause.

> **Same-org_id re-enrolment gate.** Re-registering the **same** org id requires
> the old key to be **revoked first** — this runbook therefore revokes (step 2)
> before the new genesis (step 3). The new-genesis-first variant (old and new key
> briefly both valid) is only available when you rotate to a **distinct** org id;
> it is not covered here.

> **Secrets stay out of the repo.** Key material and per-node gateway secrets are
> referenced by name only. Never paste XMSS secret keys into tickets, chats, or
> git.

---

## 1. Owner-side bootstrap of the new org key

All signing in this section happens on the offline laptop. Every `gen-bootstrap`
run for the **new** org key shares **one** `--key-index-db` file
(`org-key-index.db`) and runs **serialized** — never two `gen-bootstrap` runs
concurrently on the same org key (SQLite transactions do not make
load→sign→save atomic across processes; concurrent runs can reuse a leaf).

```bash
# 1a. New org genesis (signs at leaf 0, persists {index, sk} to the shared DB)
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --attestation-file /data/endorse_att.bin \
  --not-before <unix_epoch_sec> --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/new_genesis.hex
# Capture the printed "org_genesis event_id: <64-hex>" → NEW_GENESIS_EVENT_ID

# 1b. sead_v1.4.0 and later only: revoke EACH active edge authorization of the
#     org, signed with the NEW org key (one leaf per run)
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-revocation \
  --org-id <org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --edge-id <edge_id_hex> \
  --auth-event-id <current_edge_authorization_event_id_64hex> \
  --reason "org key rotation" \
  --key-index-db /data/org-key-index.db \
  --out-file /data/edge_revoke_<edge_id_hex>.hex

# 1c. Edge authorization for EACH edge you keep (one leaf per run)
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --genesis-event-id "$NEW_GENESIS_EVENT_ID" \
  --edge-id <edge_id_hex> --edge-pk <edge_pk_hex> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/edge_auth_<edge_id_hex>.hex

# 1d. sead_v1.4.0 and later only: authorize EACH kept edge's token key (one leaf
#     per run). The token key itself doesn't change.
#     gen-bootstrap doesn't print 1c's event_id: it is characters 27 to 90 of
#     the envelope's hex, after a fixed prefix.
cut -c1-26 edge_auth_<edge_id_hex>.hex    # must print a50165312e312e32020a035820
EDGE_AUTH_EVENT_ID="$(cut -c27-90 edge_auth_<edge_id_hex>.hex)"
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap token-signing-key-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <new_org_secret_key_hex> \
  --org-public-key <new_org_public_key_hex> \
  --edge-id <edge_id_hex> \
  --token-public-key <token_pk_hex> \
  --edge-authorization-event-id "$EDGE_AUTH_EVENT_ID" \
  --not-before "$(date +%s)" --not-after 0 \
  --key-index-db /data/org-key-index.db \
  --out-file /data/token_auth_<edge_id_hex>.hex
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

## 2. Revoke the old key

Generate the `org_key_revoke` envelope with the **old (active)** org key — the
revoke is self-signed by the key it revokes (see
[bootstrap-genesis.md — Key revocation](bootstrap-genesis.md#key-revocation)):

```bash
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-key-revoke \
  --org-id <org_id_hex> \
  --org-signing-key <old_org_secret_key_hex> \
  --org-public-key <old_org_public_key_hex> \
  --reason "key rotation" \
  --out-file /data/org_revoke.hex
```

> **`sead_v1.4.0` and later:** add `--key-index-db` with the file that holds the
> **old** key's state, so the revoke takes an unused leaf. It can be the same
> `org-key-index.db` as in step 1, which keeps one row per key. When that state
> is lost or behind, the revoke can reuse a leaf: sign nothing else with the old
> key.

**POST the revoke to every node** — every sead-core must observe the revocation
before it will accept the same-org re-genesis of step 3; a node that never sees
it keeps trusting the old key:

```bash
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat org_revoke.hex)\"}"
done
# Expected per node:
# {"event_id":"<64-hex>","event_type":2,"event_type_name":"org_key_revoke","status":"accepted"}
```

Verify on **each** node that the old key is no longer active:

```bash
curl -sk https://<node>:30080/orgs/<org_id_hex> -H "Authorization: Bearer <secret>"
```

## 3. New genesis + edge authorizations

POST the envelopes generated in step 1 to **every** node, in the order 3a to 3d
(the envelope bytes — and therefore the `event_id`s — are identical on every
node). Go on to the next step only when every reply to the current one says
`"status":"accepted"`.

> **`sead_v1.4.0` and later: order matters.** sead-core refuses a new
> authorization for an edge that still has an active one (`ERR_DUPLICATE_EDGE`),
> so 3b goes before 3c; and it refuses a token-key authorization whose edge
> authorization it doesn't hold, so 3c goes before 3d. **Never POST 3b again
> once 3c has landed on that node:** it would revoke the new authorization and
> the token key too. If that happens, POST 3c and then 3d again on that node.

```bash
# 3a. New org genesis — every node
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat new_genesis.hex)\"}"
done
# Expected: {"event_type":1,"event_type_name":"org_genesis","status":"accepted"}

# 3b. sead_v1.4.0 and later only: edge revocation — every node, every edge, once
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat edge_revoke_<edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":11,"event_type_name":"edge_revocation","status":"accepted"}

# 3c. Edge authorization (new key) — every node, every edge you keep
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat edge_auth_<edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":10,"event_type_name":"edge_authorization","status":"accepted"}

# 3d. sead_v1.4.0 and later only: token-key authorization — every node, every edge you keep
for NODE in https://edge-a.example.com:30080 https://edge-b.example.com:30080; do
  curl -sk -X POST "$NODE/events" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer <node SEAD_AUTH_SECRET>" \
    -d "{\"envelope_hex\": \"$(cat token_auth_<edge_id_hex>.hex)\"}"
done
# Expected: {"event_type":12,"event_type_name":"token_signing_key_authorization","status":"accepted"}
```

Verify on **each** node:

```bash
curl -sk https://<node>:30080/orgs/<org_id_hex> -H "Authorization: Bearer <secret>"
# Expected: {"status":"active","org_pk_hex":"<new_org_pk_hex>"}

curl -sk https://<node>:30080/edges/<org_id_hex>/<edge_id_hex> -H "Authorization: Bearer <secret>"
# Expected: {"status":"authorized","edge_pk_hex":"<edge_pk_hex>"}

# sead_v1.4.0 and later only:
curl -sk https://<node>:30080/events/<token_key_authorization_event_id_64hex> -H "Authorization: Bearer <secret>"
# Expected: HTTP 200, the stored event
```

On `sead_v1.4.0` and later, skip section 4 and go on with section 5.

## 4. Index handoff — merge `org-key-index.db` into each edge's `edge.db`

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

Update the node's `.env` (per edge) to the new identity:

| Variable | New value on rotation |
|---|---|
| `EDGE_TOKEN_SIGNING_KEY_FILE` | **unchanged** — after the token-key cutover the edge holds a per-edge token key, not the org key (see README, "Token-key cutover"). On an org-key rotation the token key itself does not change; steps 1d and 3d authorize it again under the new org key, and the edge's tokens verify again once 3d lands. |
| `EDGE_TOKEN_PUBLIC_KEY_FILE` | unchanged (same reason) |
| `EDGE_ORG_ID` | unchanged for a same-org_id rotation; new org id only in the distinct-org variant |
| `EDGE_ID` / `EDGE_SIGNING_KEY_FILE` | only if the **edge** key is rotated too |
| `EDGE_AUTHORIZATION_EVENT_ID` | leave empty (auto-resolved from sead-core) or set to the new `edge_authorization` event id |
| `GOSSIP_ORG_ID` / `GOSSIP_OBSERVE_ORGS` | unchanged for same-org_id; new org id in the distinct-org variant |
| `GOSSIP_BOOTSTRAP` | unchanged (transport PeerIDs are not org identity) |
| `OBSERVER_ORG_ID` (explorer) | same rule as `GOSSIP_ORG_ID` |

Then recreate the stack **in full**:

```bash
cd ~/stardome-sead
docker compose up -d --force-recreate
```

`--force-recreate` is needed because a same-org_id rotation can leave `.env`
unchanged, and a plain `up -d` then recreates nothing. edge-service reads its
`edge_authorization` event id only at startup, so until it restarts its commits
keep naming the old one.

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

- **`SEAD_AUTH_SECRET` is per-edge.** Each node's gateway enforces its own
  shared secret; each broker must present the secret of **its own** edge. If
  the rotation is also an opportunity to refresh them: generate a fresh
  `openssl rand -hex 32` per edge, set it in that node's `.env` (gateway) **and**
  the broker's env, then recreate both. Never reuse one secret across edges.
- **Broker `EDGE_ORG_ID`** must match the org id the broker ingests for —
  unchanged for a same-org_id rotation; update it (and the broker's target
  edge) in the distinct-org variant.
- **Old-key tokens are dead.** Anything signed by the revoked org key —
  pre-generated `gen-token` strings, `GATEWAY_EDGE_TOKENS`,
  `GATEWAY_PEER_TOKEN` values derived from the old key — is rejected after the
  revoke lands. Regenerate peer tokens against the new key on every node and
  update `GATEWAY_PEERS`/`GATEWAY_PEER_TOKEN`/`GATEWAY_EDGE_TOKENS` where they
  embed old-key material.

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

Run all gates on **every** edge before declaring the rotation done:

1. **Org + edge status** (step 3 checks) show the **new** `org_pk_hex` active
   and every edge authorized.

2. **The new authority took.** Use the check for your release.

   **`sead_v1.4.0` and later** — on every node, each edge has one active
   authorization and one active token key, both from this rotation:

   ```bash
   MP="$(docker volume inspect -f '{{ .Mountpoint }}' stardome-sead_sead_core_data)"
   for t in edge_keys token_keys; do
     echo "$t"
     sudo sqlite3 -readonly "$MP/sead.db" \
       "SELECT lower(hex(edge_id)), lower(hex(source_event_id)) FROM $t
        WHERE org_id = X'<org_id_hex>' AND revoke_time IS NULL;"
   done
   ```

   The event ids must be those of steps 1c and 1d, and no edge you did not
   authorize in step 1c may appear. Don't look for the new org key in `edge.db`:
   it must not be there.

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

3. **Live commit flow** — trigger (or wait for) one `edge_commit` on the edge and
   confirm it is accepted by sead-core and pinned. The edge key signs the
   commit. The per-pin token is signed by the edge's **token key** on
   `sead_v1.4.0` and later, and by the **new** org key before it.

4. **Cross-edge explorer check** — open each edge's explorer and confirm it
   shows the **peer edge's new commits** for the org (identical head sets on
   both explorers, matching the `topic peers=1` from section 7). Replication
   that stopped with the old org id but resumes only locally means a gossip-node
   kept stale `GOSSIP_*` env — go back to section 5.

5. **Old key is dead** — replay an envelope signed with the old key against a
   node and confirm it is rejected. On `sead_v1.4.0` and later, replay an edge's
   **old** `token_signing_key_authorization` and expect HTTP 400 with
   `ERR_INVALID_SIGNATURE`; don't use an old edge authorization, which is
   refused as a duplicate whichever key signed it. Before `sead_v1.4.0`, any such envelope
   (e.g. an old edge-authorization) will do.

## If something fails

- **Revoke accepted on only some nodes:** re-POST step 2 to the missing nodes;
  do not proceed to step 3 until every node shows the revoke.
- **edge-service fail-fast on start** (`edge_authorization` not resolvable):
  step 3c has not landed on that node — POST it there, then
  `docker compose up -d edge-service`.
- **Step 3c answers `ERR_DUPLICATE_EDGE`** (`sead_v1.4.0` and later): the edge
  still has an active authorization on that node. List it as in gate 2 of
  section 8. When it is the old one, POST 3b, then 3c, then 3d. When it is
  already the new one, go on with 3d and do **not** POST 3b again.
- **Pins fail after step 3** (`sead_v1.4.0` and later): step 3d has not landed on
  a node that verifies the edge's tokens — POST it there.
- **Leaf index looks wrong at any point:** the rotation rule applies — the key
  whose index state is in doubt is **revoked and replaced**; never resume
  signing from a reset or unverified index.

---

*The steps for releases before `sead_v1.4.0` were proven live on the 2026-11-10
rotation (both lab edges). The steps for `sead_v1.4.0` and later were checked
against the source and have not been run end to end. Primitives and envelope
formats: [bootstrap-genesis.md](bootstrap-genesis.md). VPS/mesh
details: [setup-vps.md](setup-vps.md).*
