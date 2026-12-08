# Remove a Node — Runbook

Procedure for **retiring a node for good**: its edge is revoked on every node
of the org, and only then is its stack stopped and its volumes and key files
deleted.

> **This is the only procedure that deletes a node's volumes or key files.**
> Every other procedure — install, update, rollback, replace — keeps them.
> Never run `docker compose down -v`, or delete `edge_data`, `edge.db` or a
> key file, outside step 4 below, and never before step 3 has passed.

Every step below is run by hand, in this order. Signing runs on the **secure,
offline laptop** that holds the org key; the other steps run on the nodes, as
each step says.

## From `sead_v1.4.0` on: no org-key rotation

From `sead_v1.4.0`, the
[token-key cutover](../README.md#token-key-cutover-sead_v140), edge-service
signs auth tokens with a per-edge token key and holds no org key. The org key
signs only on the offline laptop, so removing a node needs **no org-key
rotation**: follow steps 1–5 below.

This holds as long as the offline `org-key-index.db` is past every leaf the org
key has signed at, as for an org created on `sead_v1.4.0`. An org whose edges
ran a release before `sead_v1.4.0` signed org-key leaves on those edges, which
the offline index may not include
([Org-key leaf consumption](bootstrap-genesis.md#3-first-edge-service-start)):
until its index is past them, remove the node as the next section describes.

## Releases before `sead_v1.4.0`: the revocation is part of an org-key rotation

This section applies only to an org whose edges run a release before
`sead_v1.4.0`. Before it, every edge-service signs auth tokens and the
replication endpoint catalog with the **org key**, and keeps the org key's
signer state in its own `edge.db`. The offline laptop's `org-key-index.db` is
then behind the leaves the edges have signed at, so signing the revocation
from it can reuse a leaf
([XMSS key state persistence](../README.md#xmss-key-state-persistence-org-and-edge-keys)).

On such an org, remove the node as part of an org-key rotation, following
[org-key-rotation.md](org-key-rotation.md) and authorizing only the edges you
keep; the removed edge is then not authorized under the new key. Then go on
with step 4 below.

## Prerequisites

- The **offline laptop** with the org key (`org.keys`), the org's
  `org-key-index.db`, which every `gen-bootstrap` run for this org key shares
  ([Seed the org key index](bootstrap-genesis.md#seed-the-org-key-index-into-edge-service-bootstrap--seed--first-start)),
  and the `gen-bootstrap` image.
- The removed node's edge ID and the event_id of its `edge_authorization`,
  kept from its enrollment.
- The gateway URL and `SEAD_AUTH_SECRET` of **every node** of the org, the
  removed one included, and the operators who manage their `.env`.

## 1. Sign the edge revocation (offline laptop)

Sign an `edge_revocation` (event_type 11), which names the removed edge's
`edge_authorization` in its `dependency_refs`, with the org key and the
**shared** `--key-index-db`, so the signature takes the next unused leaf, and
never in parallel with another `gen-bootstrap` run for this org key:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-revocation \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --edge-id <removed_edge_id_hex> \
  --auth-event-id <removed_edge_authorization_event_id_64hex> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/edge-revocation.hex
```

`--revoke-time` defaults to now.

## 2. Post the revocation to every node

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://<node>:30080/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat edge-revocation.hex)\"}"
```

Repeat for every node of the org. Gossip also spreads the event, but posting it
to each node does not wait on the mesh.

## 3. Check that every node lists the revocation

On **every** node, the removed one included:

```bash
curl $CURL_TLS https://<node>:30080/edges/<org_id_hex>/<removed_edge_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: a status other than "authorized"
```

Do not go on until every node answers so. A node that still reports
`"authorized"` has not accepted the revocation: post it there again, and check
the node's sead-core logs for why.

## 4. Stop the node and delete its volumes and key files (removed node)

Only now, on the removed node, from its deployment clone:

```bash
docker compose down -v                          # stops the stack; deletes sead_core_data, pin_data, sourcedata_data
docker volume rm stardome-sead_edge_data        # external, so `down -v` keeps it; holds edge.db
```

Then delete its key files and secrets, each at the path its `.env` names:

- edge-service's key files: from `sead_v1.4.0` on, `EDGE_SIGNING_KEY_FILE`,
  `EDGE_TOKEN_SIGNING_KEY_FILE` and `EDGE_TOKEN_PUBLIC_KEY_FILE`; before it,
  `EDGE_SIGNING_KEY_FILE`, `EDGE_ORG_SIGNING_KEY_FILE` and
  `EDGE_ORG_PUBLIC_KEY_FILE`;
- the gossip identity key, in `GOSSIP_IDENTITY_DIR`;
- `./secrets/` and `.env`.

Check that none remain:

```bash
docker volume ls --filter name=stardome-sead    # → no volume of this node
ls -la <each path above>                        # → No such file or directory
```

## 5. Drop the node from its peers

Each remaining node's operator removes the node's multiaddr from
`GOSSIP_BOOTSTRAP`, and its entry from `GATEWAY_PEERS` when it has one, then
recreates the services, staggered as
[org-key-rotation.md — Gossip restart guidance](org-key-rotation.md#7-gossip-restart-guidance-stagger-15-s)
describes:

```bash
docker compose up -d gossip-node gateway
```
