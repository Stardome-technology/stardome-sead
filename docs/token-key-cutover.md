# Token-key cutover (`sead_v1.4.0`)

> Steady-state summary for new deployments: README,
> [Token-key cutover](../README.md#token-key-cutover-sead_v140). This doc is
> the deep reference: history, the per-edge cutover order, the 1.4.0/1.4.1
> start refusal, and the high-water-mark migration.

## What changed

Since the token-signing-key change, edge-service mints per-pin auth tokens with
a **per-edge token key** instead of the org root. The org root private key no
longer lives on the edge (that removal is the security payoff), and the org
public key is dropped too — its only consumer was the org signer's constructor.
This stack's compose and `.env.example` are at the **post-cutover** steady
state: `EDGE_TOKEN_SIGNING_KEY_FILE` (+ public) replace both
`EDGE_ORG_SIGNING_KEY_FILE` and `EDGE_ORG_PUBLIC_KEY_FILE`.

**Deploy edge-service 1.4.2 or later.** The token key came with `sead_v1.4.0`,
but 1.4.0 and 1.4.1 are deprecated
([Do not install 1.4.0 or 1.4.1](#do-not-install-140-or-141)). Nodes still
running the `0.1.0` images must keep the org-key configuration until they
upgrade (the old binary does not understand the token-key flags).

**There is no edge-side dual-key window.** A v1.4.0 edge-service has **no org
key flags at all** — they were removed with the org signer, and the binary
rejects them as unknown options. The compatibility window is **core-side only**:
a v1.4.0 sead-core still validates `sead_v1.3.0` / org-signed tokens until they
expire, while edges sign new tokens with their per-edge key. Nothing can be
re-added on the edge to bridge the two.

## Cutover order per edge (ordered, no flag day)

0. **sead-core 1.4.2 or later on ALL nodes first** — a v1.3.0 core answers
   `501` to the `token_signing_key_authorization` event type.
1. **Mint a fresh token keypair per edge** (`keygen --label token`, OID
   `0x12`) — a distinct XMSS tree from the edge DAG key and the org root. The
   token key lives only on that edge; it never needs to exist on the offline
   laptop.
2. **Authorize it offline**: the org tool issues a
   `token_signing_key_authorization` for the edge's token public key (org root,
   offline laptop — never mounted on the edge). The signing runs share the one
   canonical `--key-index-db` on the laptop
   ([bootstrap-genesis.md](bootstrap-genesis.md#1-bootstrap-with-a-shared---key-index-db));
   do **not** copy that DB to the edge — it holds the org key's full secret
   key and the laptop keeps signing with it.

   > **⚠️ The laptop's index can be behind.** An edge that ran a release before
   > `sead_v1.4.0` signed with the org key too, and kept that key's index in its
   > own `edge.db`. Signing from the laptop's DB can then reuse a leaf, which
   > leaks the org key. If any edge of the org ran such a release, bring the DB
   > up to date before you sign:
   >
   > 1. Stop edge-service on **every** edge of the org
   >    (`docker compose stop edge-service`), and keep it stopped until step 3
   >    starts 1.4.2 or later there with the token key. An earlier release would
   >    sign with the org key again, and the index you read would be behind.
   > 2. Read the org key's `idx` in every `edge.db` and in the laptop's DB, as
   >    [Find an unused leaf of the old key](org-key-rotation.md#find-an-unused-leaf-of-the-old-key)
   >    describes, with this org's id as `<old_org_id_hex>`. If the `edge.db` of
   >    an edge that signed with the org key is gone or was restored from a
   >    backup, don't sign: [rotate the org key](org-key-rotation.md) instead.
   > 3. If the highest `idx` is an edge's, export that **whole row** with that
   >    section's command, and use the exported file as the laptop's
   >    `--key-index-db`. Don't edit `idx` by hand: the row also holds the secret
   >    key's state (`sk`), and the signer resumes from that.
   > 4. Sign **every** edge's authorization from that one DB, one run at a time.
   >
   > Any copy of an `edge.db` or of that row holds the org's **secret key**: keep
   > it at mode `0600`, and delete it after use. Only the laptop's DB stays: every
   > later signature with the org key continues from it.

3. **Deploy edge-service 1.4.2 or later with the token key only** and verify:
   ingest, pin, and IPFS `/auth/verify` green on the token shape. The edge holds
   no org key material at any point in this procedure.
4. **Confirm the org root is absent** from the edge (`ps` / mount check) and
   that ingest + `/auth/verify` stay green. This is the payoff, verified
   hardest.

## Do not install 1.4.0 or 1.4.1

**1.4.0 and 1.4.1 are deprecated for every node**, whenever its edge was
enrolled: don't install them, update to them or roll back to them. Their
edge-service checks one high-water mark for the whole of `edge.db`, and can
refuse to start when `edge.db`'s `key_index` holds another key's row above the
edge key's. An edge that ran a release before the cutover is the usual case,
since the org key's row stays in its `edge.db`
([stardome-sead#79](https://github.com/Stardome-technology/stardome-sead/issues/79)).

Pin images **1.4.2 or later**, which keep one mark per key and handle the old
shared one (next section). A node never rolls back to a release before 1.4.2,
nor across the cutover ([rollback-runbook.md](rollback-runbook.md)).

## High-water mark at the first 1.4.2 start

edge-service keeps a high-water mark beside `edge.db` to detect a rewind of
the signer state. Releases before the per-key split stored **one shared mark**
in `edge.db.hwm`; 1.4.2 keeps a mark **per key**.

At its first start on such a node, 1.4.2 migrates the shared mark
automatically — no manual step:

- it explains the old shared mark against the non-signing rows
  (`explained by non-signing row … at N` — typically the org row, whose index
  the pre-cutover edge-service advanced by catalog/token signatures);
- it creates the **edge key's** mark at the edge key's DB index and reconciles
  (`mark == DB index (N)`);
- it creates the **token key's** mark at 0;
- it leaves `edge.db.hwm` in place, untouched.

The log tells the whole story; a correct migration needs no operator action.

**Caveat:** a rewind of `edge.db` that happened **before** that first 1.4.2
start is not detected — the migrated mark matches the rewound DB, and nothing
else remembers the higher index. A rewind **after** the migration is caught by
the per-key marks. This is why restoring a stale `edge.db` (or losing
`edge_data`) remains a **key-rotation event**, never a re-provisioning step —
see the README,
[XMSS key state persistence](../README.md#xmss-key-state-persistence-org-and-edge-keys).
