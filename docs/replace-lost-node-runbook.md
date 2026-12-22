# Replace a Lost Node — Runbook

Procedure for bringing up a **new node in place of one that is lost**: its
host, its disk or its `edge_data` volume is gone, or can no longer be trusted.
The new node gets a **new edge key**, a **new `edge_authorization`** signed
offline with the org key, a **new token key** with its own
`token_signing_key_authorization`, also signed offline, and a **new gossip
PeerId**; the lost edge's authorization is revoked. Nothing of the lost node is
restored.

Every step below is run by hand, in this order. Signing steps run on the
**secure, offline laptop** that holds the org key; node steps run on the new
host or on the surviving nodes, as each step says.

## Never do

- **Never restore `edge.db`**, from a backup, a snapshot or the lost disk.
  `edge.db` holds the XMSS signer state of the keys the node signed with; a
  stale copy resumes signing at leaves already used, which leaks the key
  ([XMSS key state persistence](../README.md#xmss-key-state-persistence-org-and-edge-keys)).
  `scripts/backup_databases.sh` excludes it for this reason.
- **Never reuse the lost node's edge key or token key**, its edge ID or its
  key files, even when the disk turns up again: their signer state is lost
  with `edge.db`.
- **Never run the old node again** if it comes back. Remove it as a node that
  holds a revoked edge: stop its stack and delete its volumes and key files.

## What happens to the lost edge's history

The replacement revokes the lost edge (step 4), and from `sead_v1.4.3` every
node rejects a revoked edge's commits — including commits signed **before**
the revocation. This is by design: a node that accepted them would rebuild
state signed by an identity the protocol declares dead.

Consequences:

- The new node does **not** sync the lost edge's past commits. That history
  lives only on the nodes that received it before the revocation.
- The revocation does not remove events already stored on a surviving node —
  the DAG is append-only — but a node that learns the revocation first will
  not accept those commits from a peer that lacks them.
- Where the history must be kept, back up a surviving node's `sead.db`
  (`scripts/backup_databases.sh`, which excludes `edge.db` by design)
  **before** posting the revocation in step 5: once the revocation has
  landed, sync will not deliver those commits to a fresh node.

## Releases before `sead_v1.4.0`: rotate the org key instead

This section applies only to a lost node that ran a release before
`sead_v1.4.0`, the [token-key cutover](token-key-cutover.md).
Before it, edge-service signs auth tokens and the replication endpoint catalog
with the **org key**, so the lost node's `edge.db` also held the org key's live
signer state. Losing it is a **rotation event for the org key**, not only for
the edge key
([XMSS key state persistence](../README.md#xmss-key-state-persistence-org-and-edge-keys)):
the offline laptop's `org-key-index.db` is behind the leaves the lost node
signed at, so signing from it can reuse a leaf.

For such a node, follow [org-key-rotation.md](org-key-rotation.md) instead of
steps 2–5 below: it signs a new genesis and an `edge_authorization` for every
edge, the new one included. A new org key needs its own module endorsement, so
plan for it.

From `sead_v1.4.0` on, edge-service holds no org key, so the rest of this
runbook applies, with no org-key rotation, as long as the offline
`org-key-index.db` is past every leaf the org key has signed at, as for an org
created on `sead_v1.4.0`. An org whose edges ran a release before
`sead_v1.4.0` signed org-key leaves on those edges, which the offline index may
not include
([Org-key leaf consumption](bootstrap-genesis.md#3-first-edge-service-start)):
until its index is past them, follow the rotation above. Bringing the index up
to the org key's row in a stopped edge's `edge.db` counts only the leaves that
edge spent: when the lost node ever ran a release before `sead_v1.4.0`, its
`edge.db` is gone with the leaves it spent, so follow the rotation above.

## Prerequisites

- The **offline laptop** with the org key (`org.keys`), the org's
  `org-key-index.db`, which every `gen-bootstrap` run for this org key shares
  ([Seed the org key index](bootstrap-genesis.md#seed-the-org-key-index-into-edge-service-bootstrap--seed--first-start)),
  the `keygen` image, and a `gen-bootstrap` image with the
  `token-signing-key-authorization` subcommand.
- Every surviving node on sead-core `sead_v1.4.0` or later, since an older
  sead-core answers `501` to a `token_signing_key_authorization`
  ([Token-key cutover](token-key-cutover.md)).
- The org's `org_genesis` event_id and envelope, and the lost edge's ID and
  `edge_authorization` event_id, all kept from its enrollment.
- The gateway URL and `SEAD_AUTH_SECRET` of **every surviving node**, and the
  operators who manage their `.env`.
- A new host, prepared as the README's
  [Step 2 — Deploy the stack](../README.md#step-2--deploy-the-stack) and
  [docs/setup-vps.md](setup-vps.md) describe, with a **new, empty**
  `edge_data` volume (`docker volume create stardome-sead_edge_data`) and an
  empty `GOSSIP_IDENTITY_DIR`.

## 1. Generate the new edge key (offline laptop) and token key (new host)

Generate the new edge key on the offline laptop:

```bash
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --label edge --oid 0x12
```

Save its `ID`, `PUBLIC_KEY` and `SECRET_KEY` as
[Step 1 — Generate keys](../README.md#step-1--generate-keys) describes. Check
that the new `ID` differs from the lost edge's.

Generate the new token key, a separate XMSS tree, with the same command on the
new host: the token key lives only on its edge and never needs to exist on the
offline laptop
([Token-key cutover](token-key-cutover.md)). Keep its
`SECRET_KEY` on the new host, take only its `PUBLIC_KEY` to the offline laptop
for step 3, and check that it differs from the new edge key's.

## 2. Sign the new edge's authorization (offline laptop)

Sign with the org key and the **shared** `--key-index-db`, so the signature
takes the next unused leaf, and never in parallel with another
`gen-bootstrap` run for this org key:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --genesis-event-id <org_genesis_event_id_64hex> \
  --edge-id <new_edge_id_hex> \
  --edge-pk <new_edge_pk_hex> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/new-edge-authorization.hex
```

`--not-before` defaults to now and `--not-after` to `0`, no expiry. Keep the
envelope; its event_id is the new edge's authorization.

## 3. Authorize the new token key (offline laptop)

Sign a `token_signing_key_authorization` (event_type 12) for the new token
key's public key, with the same `--key-index-db`, after step 2 has exited. It
names step 2's event_id, and this subcommand has no defaults for
`--not-before` and `--not-after`:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap token-signing-key-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --edge-id <new_edge_id_hex> \
  --token-public-key <new_token_pk_hex> \
  --edge-authorization-event-id <new_edge_authorization_event_id_64hex> \
  --not-before "$(date +%s)" \
  --not-after 0 \
  --key-index-db /data/org-key-index.db \
  --out-file /data/new-token-key-authorization.hex
```

## 4. Revoke the lost edge (offline laptop)

Sign an `edge_revocation` (event_type 11) for the lost edge, with the same
`--key-index-db`, after step 3 has exited:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-revocation \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --edge-id <lost_edge_id_hex> \
  --auth-event-id <lost_edge_authorization_event_id_64hex> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/lost-edge-revocation.hex
```

## 5. Post the three envelopes to every surviving node

For each surviving node, post the revocation, then the new authorization, then
the token key's authorization:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
for f in lost-edge-revocation.hex new-edge-authorization.hex new-token-key-authorization.hex; do
  curl $CURL_TLS -X POST https://<node>:30080/events \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
    -d "{\"envelope_hex\": \"$(cat "$f")\"}"
done
```

Check each node:

```bash
curl $CURL_TLS https://<node>:30080/edges/<org_id_hex>/<new_edge_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: {"status":"authorized", ...}
curl $CURL_TLS https://<node>:30080/edges/<org_id_hex>/<lost_edge_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: a status other than "authorized"
curl $CURL_TLS https://<node>:30080/events/<new_token_key_authorization_event_id_64hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: HTTP 200, the stored event
```

## 6. Bring up the new node, without edge-service

On the new host, write edge-service's three key files from the **new** edge
key and the **new** token key, as
[Key files](../README.md#key-files) describes, and `.env` as
[Configure](../README.md#configure) describes, with:

- `EDGE_ID` set to the new edge ID;
- `GOSSIP_BOOTSTRAP` listing the surviving nodes' multiaddrs;
- no `COMPOSE_PROFILES=edge` yet, and
  `GATEWAY_HEALTH_BACKENDS=sead-core,storage,source-data`, so the gateway's
  health leaves out edge-service until the node is enrolled.

Then start it and check that it is healthy:

```bash
docker compose up -d --wait
curl -k https://localhost:30080/health
```

gossip-node finds no key in the empty `GOSSIP_IDENTITY_DIR` and generates a new
one: the new node has a **new PeerId**. Read it:

```bash
docker compose logs gossip-node | grep "peer ID"
```

## 7. Enroll the new node

Post the org's `org_genesis` envelope, then the new authorization from step 2,
then the token key's authorization from step 3, to the new node, as in step 5
with `https://localhost:30080`. When gossip has already synced the genesis, its
POST answers that the event exists; when the authorization arrives before the
genesis, sead-core holds it pending until the genesis lands. Check that
`GET /edges/<org_id_hex>/<new_edge_id_hex>` reports `"authorized"` and that
`GET /events/<new_token_key_authorization_event_id_64hex>` answers 200.

Then add `COMPOSE_PROFILES=edge` to `.env`, remove the
`GATEWAY_HEALTH_BACKENDS` line so the default applies, and start
edge-service with a fresh `edge.db`:

```bash
docker compose up -d --wait
curl -k https://localhost:30080/health   # every backend ok, edge-service included
```

## 8. Send the new PeerId to the peers

Send each surviving node's operator the new node's multiaddr,
`/ip4/<new-host-ip>/tcp/31002/p2p/<new-peer-id>`. Each replaces the lost
node's entry in its `GOSSIP_BOOTSTRAP` and recreates gossip-node, staggered as
[org-key-rotation.md — Gossip restart guidance](org-key-rotation.md#7-gossip-restart-guidance-stagger-15-s)
describes:

```bash
docker compose up -d gossip-node
```

## 9. Verify

On the new node and each surviving node:

```bash
docker logs --since 5m "$(docker compose ps -q gossip-node)" 2>&1 | grep "topic peers"
# Expected: "published frontier for org <org_id> (N heads, topic peers=N)", N > 0
```

The new node is replaced once its `/health` reports every backend ok, it
publishes frontiers for the org with `topic peers` above 0, and every
surviving node reports the new edge `authorized` and the lost edge not.
