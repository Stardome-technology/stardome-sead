# Proposal: Integrator Runtime-Ops Guide (commit → pin → store)

## Why

The public `README.md` walks an operator through deploying a SEAD instance
(keys, stack, genesis, edge authorization, IPFS pinning) but stops at the
**deployment** boundary. It never states the **runtime contract** an integrator's
own firmware must satisfy once it has produced a Stardome hardware attestation:
where to commit the payload hash, where to pin the artifact, and where the source
data lives. Today that contract is only discoverable by reading the reference
broker's code and the gateway handlers.

The reference broker (`stardome-sead-broker`) is explicitly a **boilerplate**
implementation — it mimics the host firmware attached to a real Stardome module
so anyone can drive a module over UART from a laptop. Production hosts run their
own firmware, which may or may not mirror the broker. Integrators therefore need
the **operations contract stated directly**, not inferred from broker behaviour.

Two concrete gaps surfaced while drafting this:

1. **The commit step is under-specified.** Integrators must POST the **artifact**
   (base64 canonical-CBOR `stardome_attestation`) to the gateway's `POST /ingest`;
   the gateway derives `payload_hash = SHAKE256(artifact)`. It is easy to assume
   you POST the hash — you do not.
2. **The Merkle tree is not pinned by the SEAD pipeline.** Only the raw
   `stardome_attestation` CBOR bytes are pinned. The tree and inclusion proof are
   the integrator's responsibility. The schema reserves `tree_cid` (field 96 on
   `edge_commit_body`, `sead_v1.4.0.cddl`) to bind a tree CID to the commit, but
   it is **specified, not yet implemented** — no producer sets it today.

## What Changes

- New `README.md` section **"Step 5 — SEAD runtime operations (integrator)"**
  documenting the three runtime operations in order — **commit → pin → store** —
  each with the exact endpoint, auth, body, and response:
  - **5.1 Commit** — `POST /ingest` on the gateway; artifact is base64 canonical
    CBOR; the gateway derives `payload_hash = SHAKE256(artifact)`; org-boundary
    auth; `201` receipt response; lookup routes.
  - **5.2 Pin** — the two equivalent paths: gateway `POST /pin`
    (`{artifact(hex), auth_token}` → `{cid, payload_hash, status}`) and direct
    node `POST /api/v0/add`; plus the explicit "only the attestation CBOR is
    pinned, not the tree" note.
  - **5.3 Store** — source data lives on the integrator's remote storage;
    `source-data-service` provides controlled disclosure via
    `POST /disclosure/request`.
  - **5.4 Optional — tree pinning** — document `tree_cid` (field 96) as the
    specified-but-not-yet-implemented way to bind a Merkle-tree CID to the
    commit, with the resolution path
    `payload_hash → edge_commit (field 3) → tree_cid (field 96) → IPFS`.
- A short framing note that the broker is a **reference, not a dependency**.

No code, schema, or protocol changes — documentation only.

## Capabilities

### New Capabilities

None — documentation-only change (no spec-level behavior changes).

### Modified Capabilities

None.

## Impact

- `README.md` only (new "Step 5" section between "Step 4 — IPFS pinning" and the
  "Git workflow" section).
- No runtime behavior, API, or schema impact.
- **Cross-repo scope — decided (2026-11-28):** the main-flows knowledge
  (commit → pin → store) is **centralized here, in `stardome-sead`**. The broker
  README (`stardome-sead-broker`) is **not** a second home for this contract: it
  should only briefly explain what the broker is and how to use it, and link to
  this guide for the runtime operations. No companion change is opened in the
  broker repo for this content.
