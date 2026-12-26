# Add or Retire a Replication Node — Procedure

Procedure for **changing which nodes represent an org for replication**:
adding a replication node, retiring one, or changing a listed node's
address. The org re-asserts its **replication endpoint catalog**
(`replication_endpoint_catalog`, event_type 60) with the new endpoint set;
every observer converges on the new catalog and contacts the listed nodes.

A catalog is an **assertion, not a registry**: retiring a node from the
catalog stops it from being contacted; it does not remove anything from the
DAG. Old catalogs stay in the DAG as history on every node that received
them.

> **This procedure changes no keys and revokes nothing.** It is not the
> procedure for retiring an *edge* for good
> ([remove-node-runbook.md](remove-node-runbook.md)) or replacing a lost
> node ([replace-lost-node-runbook.md](replace-lost-node-runbook.md)). A
> node can leave the catalog and keep its edge authorization (it just stops
> serving replication for the org), and adding a replication node that is
> already an authorized edge of the org needs no new edge ceremony.

## Prerequisites

- The **offline laptop** with the org key (`org.keys`) and the org's
  `org-key-index.db`, as every `gen-bootstrap` / `gen-catalog` run for this
  org key shares
  ([Seed the org key index](bootstrap-genesis.md#seed-the-org-key-index-into-edge-service-bootstrap--seed--first-start)).
  The org key signs only on this laptop; it never leaves it.
- For each node to list: its **node id** (the gossip peer id the node
  publishes, hex) and at least one **reachable address** (multiaddr and/or
  `host:port`). These are what the catalog asserts; a listed address nobody
  can reach is a catalog bug, not a transport bug.
- `sead_v1.4.3` or later on the nodes. The catalog itself exists from
  `sead_v1.4.0`; from `sead_v1.4.3` the `gen-catalog` tool image is
  published, so no source build is needed.
- **The catalog-selection fix is currently available only from source.**
  It is in `stardome-sead-private` main (`17151b9`) but is not yet included
  in a published SEAD release, including `sead_v1.4.4`. Until the next
  release contains it, a re-issued catalog may still be ignored on nodes
  running published images. Do not re-issue a catalog against a production
  node unless it runs a build containing the fix.

> **Secrets stay out of the repo.** Key material is referenced by name only.
> Never paste XMSS secret keys into tickets, chats, or git.

## 1. Author the new catalog (offline laptop)

The catalog is a **full replacement**: every re-issue lists the WHOLE
endpoint set you want active — the nodes you keep included, the retired node
simply absent. Use `gen-catalog` (see also
[org-key-rotation.md](org-key-rotation.md), which uses the same tool):

```bash
# Dry run first: builds and validates the body and prints it WITHOUT
# signing, so no XMSS leaf is consumed. Review the endpoint set here.
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-catalog:1.4.3 \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --key-index-db /data/org-key-index.db \
  --endpoint <node_id_hex_A> --address <address_A> \
  --endpoint <node_id_hex_B> --address <address_B> \
  --dry-run

# Satisfied with the set: sign it (this consumes one org-key leaf).
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-catalog:1.4.3 \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --key-index-db /data/org-key-index.db \
  --endpoint <node_id_hex_A> --address <address_A> \
  --endpoint <node_id_hex_B> --address <address_B> \
  --out-file /data/catalog.hex
```

Each `--endpoint` starts one entry; every `--address` (and optional
`--scope frontier_replication|sync|both`) after it attaches to that entry.
The tool stamps `asserted_at` with the current time — the newest
`asserted_at` is what makes a catalog authoritative, so do not roll the
laptop's clock back between authoring and posting.

## 2. Post the catalog to every node

Same acceptance pipeline as every other org event — there is no special
channel:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://<node>:30080/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat catalog.hex)\"}"
```

Repeat for **every node of the org** — including the newly added node and
any node that is only an observer: each node resolves the authoritative
catalog from its own verified DAG state, and gossip spreads the event but
does not guarantee immediacy. A node that never receives the new catalog
keeps dialing the old set.

## 3. Check ingestion and observer convergence

`gen-catalog` prints the new catalog's `event_id` on stderr before signing.
Record it, then check on **every** node — the newly added node included —
that the event was accepted into that node's verified DAG:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS https://<node>:30080/events/<catalog_event_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: HTTP 200 and event_type 60.
```

This proves the catalog was **ingested**, not yet that the observer selected
it as the newest catalog. `GetCatalog` is internal gRPC: production compose
publishes only the gateway's `30080` and gossip's `31002`, sead-core does
not expose gRPC reflection, and its proto descriptors are not published in
the public repository — so there is no supported public `grpcurl` check.

After ingestion, watch each observer's logs for the catalog update and the
endpoint dials: the newly listed endpoint should be dialed, and the retired
endpoint should stop appearing. If a pin or sync still goes to the retired
node after every node has ingested the new catalog, either the node is
running a build without the selection fix or the problem is outside the
catalog. The catalog is authoritative for membership; what the observer
dials follows its selected catalog.

## Selection rule (what "newest" means)

The `fix-catalog-selection-by-asserted-at` fix (`stardome-sead-private`
`17151b9`) is in main but **not yet in any published SEAD release**. A build
containing it treats the catalog with the **newest `asserted_at`** as
authoritative; `event_id` (a content hash) breaks ties only, so any two
nodes holding the same catalog events always select the same one. Published
releases through `sead_v1.4.4` rank catalogs by `event_id` alone, so a
re-issued catalog can be ignored about half the time.

Two edge cases behave deliberately:

- **Future-dated winner** (the authoring laptop's clock was ahead): the
  catalog stays authoritative and each node logs a warning naming it. Only
  the org key can sign a catalog, so a future date is self-harm, not an
  attack — fix the clock and re-assert.
- **Undecodable stored catalog**: skipped and logged; the newest *readable*
  catalog stays authoritative. One unreadable stored event never fails the
  read.

## If something fails

- **Posted to one node but not the others**: nothing breaks — each node
  answers from its own state. Post the same `catalog.hex` to the missing
  nodes; the envelope is idempotent to re-post (same `event_id`, stored
  once).
- **Wrong endpoint set signed**: sign a new catalog with the corrected set
  (one more leaf) and post it — on nodes carrying the selection fix, the
  newer `asserted_at` wins. The wrong catalog stays in the DAG as history;
  nothing removes it.
- **Leaf-index guard**: `gen-catalog` refuses to sign when
  `org-key-index.db` is not past every leaf the org key has signed at, same
  rule as every other offline org-key ceremony
  ([XMSS key state persistence](../README.md#xmss-key-state-persistence-org-and-edge-keys)).
