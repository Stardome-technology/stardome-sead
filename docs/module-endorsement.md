# Module endorsement and the org lifecycle

Who an org's hardware endorsements bind, how the enrolled-module set evolves,
and when it is enforced. This is the integrator-facing view; the normative
reference lives in the SEAD service documentation (doc 14).

## What an endorsement is

An `org_genesis` body carries `module_endorsements`: one or more entries of

```text
[module_id, module_pk, merkle_root, signature]   ; module_id = SHAKE256(module_pk)
```

Each is the Stardome module's own XMSS (OID `0x05`, device-bound, never
exportable) signature over the Merkle root of
`[org_id, org_pk, not_before, not_after]`. It proves the org key was endorsed
by genuine Stardome hardware. Produce one per module with
`stardome-client endorse`, embed it with `gen-bootstrap org-genesis
--attestation-file`.

> **The leaves are the endorsement *construction*, not a core-verified field.**
> `[org_id, org_pk, not_before, not_after]` is what the module hashes into the
> Merkle tree it signs — built on the module/tool side. At genesis the core
> verifies the endorsement `signature` over the `merkle_root` under
> `module_pk`; it does **not** recompile those four leaves against the genesis
> body. The leaf↔genesis window match is therefore enforced by the tool (a
> window differing from what the module signed fails reconstruction before any
> envelope is emitted) and by the challenge surface, not by a genesis gate —
> deliberately, so a re-genesis can reuse an endorsement whose window is
> unchanged. Keep `--not-before`/`--not-after` equal to what the module endorsed.

> **Any attestation-class key passes — by design.** The genesis gate reads the
> endorsement key's scheme OID: attestation-class OIDs pass (hardware `0x05`,
> software-signer `0xF001`), DAG-internal schemes (`0x12`) are rejected before
> any persistence. There is deliberately **no registry of known Stardome
> modules**: an endorsement is the module's self-certification, and a
> core-side allowlist would be a central authority contradicting the
> decentralized model. Hardware provenance is enforced where it is
> observable — the challenge surface below — not by a genesis allowlist.

## The binding is org ↔ module

- The enrolled-module set belongs to the **org**, not to any edge. Any module
  enrolled for the org may attest for any of the org's edges.
- **Every module that will ever sign attestations for the org must be
  enrolled** — otherwise hardware challenges against that org answer
  `mismatch` for that module.
- The schema allows n endorsements per genesis (threshold k ≥ 1; module_ids
  must be distinct within the list; each signature is verified at accept).

## The enrolled set only grows

The effective enrolled set is the **append-only union** of the endorsements of
every `org_genesis` accepted for the org. No protocol event removes a module.

- **Add a module later:** post `org_key_revoke` (see `gen-bootstrap
  org-key-revoke`), then a fresh `org_genesis` for the same org key listing
  the new module. The duplicate-org gate passes because the revoked key is no
  longer active.
  - **Cost of the ceremony (valid since `sead_v1.4.3`):** the revoke cascades
    to every edge key **and** token key of the org, **permanently** — a
    revoked identity can never be re-authorized. After the ceremony each edge
    needs a **new edge key**, and so a **new edge id**
    (`edge_id = SHAKE256(edge_pk)`), a fresh `edge_authorization`, and a
    fresh event-12 `token_signing_key_authorization` before it can commit
    again. A dedicated module-extension event is designed to remove the
    ceremony and this cost; it is **not implemented and has no announced
    release** — treat the ceremony and its cost as permanent for planning.
  - Schedule the gap: between revoke and re-genesis the org key is inactive
    and edges stop committing.
  - Window-reuse trick: if the re-genesis reuses the exact same
    `not_before`/`not_after`, the existing endorsement bytes stay valid and
    only the new module must sign. Changing the window means every module
    re-endorse (module must be physically present).
- **Remove a module:** not possible via protocol. A compromised/retired
  module stays enrolled forever; the only remedy is a new org key — i.e. a new
  org (`org_id` is derived from `org_pk`).

## When enrollment is enforced

Never at ingest. Ingest validates only the DAG-layer edge signature (`0x12`).
The enrolled set is consulted only on the intentional challenge surface:
`POST /verify` on a node's gateway → `CheckHardwareConsistency` ("is the
module behind this edge the one its org enrolled?"). This is the decentralized
model: any peer may challenge any node at any time, and the answer is
re-provable for the node's whole operating life.

## "Organization" is a functional unit

An organization on the SEAD is **the smallest logical unit that can exist on
the DAG and spin edges** — not "the company that owns the modules". You may
run many orgs per operator, and you may **postpone modules**: if a module is
not online yet, genesis with what you have (k ≥ 1) and extend the enrolled
set later via revoke → re-genesis, on your own schedule. Since `sead_v1.4.3`
that lifecycle permanently retires the org's edge and token keys — see the
cost note under "The enrolled set only grows" before scheduling it.

Module sharing across orgs is protocol-legal but discouraged: the endorsement
is the org key's hardware provenance, and sharing entangles two orgs' roots
of trust. Keep enrolled sets disjoint per operational owner.

## Tooling note

`gen-bootstrap org-genesis --attestation-file` is **repeatable**: pass one
attestation file per module and the genesis carries all of them, in argument
order (duplicate modules are rejected by the tool before signing). Example
with two modules, both endorsing the same window:

```bash
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --attestation-file /data/endorse_att_m1.bin \
  --attestation-file /data/endorse_att_m2.bin \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec>
```

Modules added **after** the genesis still join via the revoke → re-genesis
lifecycle above — and, since `sead_v1.4.3`, carry its full edge re-key cost
described there. If you need to grow a module fleet without paying that cost
per addition, model each module as its own org (one genesis per module, at
manufacturing/enrolment time) instead of extending one org repeatedly.

For a module that is no longer on the bench — mounted and connected to its
host, reachable only over the integrator's network — the endorsement is
produced by the host firmware relaying the same `FLAG_SIGN` exchange. The
on-wire contract (what the firmware builds, calls, and parses back) is
[docs/remote-endorsement.md](remote-endorsement.md).
