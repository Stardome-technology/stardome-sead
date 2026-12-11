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

**Requires edge-service ≥ the sead_v1.4.0 release.** Nodes still running the
`0.1.0` images must keep the org-key configuration until they upgrade (the old
binary does not understand the token-key flags).

**There is no edge-side dual-key window.** A v1.4.0 edge-service has **no org
key flags at all** — they were removed with the org signer, and the binary
rejects them as unknown options. The compatibility window is **core-side only**:
a v1.4.0 sead-core still validates `sead_v1.3.0` / org-signed tokens until they
expire, while edges sign new tokens with their per-edge key. Nothing can be
re-added on the edge to bridge the two.

## Cutover order per edge (ordered, no flag day)

0. **sead-core ≥ v1.4.0 on ALL nodes first** — a v1.3.0 core answers `501` to
   the `token_signing_key_authorization` event type.
1. **Mint a fresh token keypair per edge** (`keygen --label token`, OID
   `0x12`) — a distinct XMSS tree from the edge DAG key and the org root. The
   token key lives only on that edge; it never needs to exist on the offline
   laptop.
2. **Authorize it offline**: the org tool issues a
   `token_signing_key_authorization` for the edge's token public key (org root,
   offline laptop — never mounted on the edge). The signing runs share the one
   canonical `--key-index-db` on the laptop
   ([bootstrap-genesis.md](bootstrap-genesis.md#1-bootstrap-with-a-shared-key-index-db));
   do **not** copy that DB to the edge — it holds the org key's full secret
   key and the laptop keeps signing with it.
3. **Deploy the v1.4.0 edge-service with the token key only** and verify:
   ingest, pin, and IPFS `/auth/verify` green on the token shape. The edge holds
   no org key material at any point in this procedure.
4. **Confirm the org root is absent** from the edge (`ps` / mount check) and
   that ingest + `/auth/verify` stay green. This is the payoff, verified
   hardest.

## Do not stop on 1.4.0 or 1.4.1

An edge enrolled **before** the cutover must not be brought to edge-service
**1.4.0 or 1.4.1**: both refuse to start when the org key's row in `edge.db`'s
`key_index` is higher than the edge key's — the state every pre-cutover edge
is in — as [stardome-sead#79](https://github.com/Stardome-technology/stardome-sead/issues/79)
describes. Pin images **1.4.2 or later**, which handle the old shared
high-water mark (next section). A node that has crossed the cutover never
rolls back to a commit before it
([rollback-runbook.md](rollback-runbook.md)).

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
