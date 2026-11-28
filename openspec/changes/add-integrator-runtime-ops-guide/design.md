# Design: Integrator Runtime-Ops Guide

See `proposal.md` for the "why". This is a documentation-only change; there are
no specs. This document fixes the **placement**, the **sourcing** of every claim,
and the **exact text** to insert, so the implementing bench has no ambiguity.

## Context

The runtime contract is spread across four repos and is only fully visible by
reading code:

| Claim | Source of truth |
| --- | --- |
| `POST /ingest` on the gateway; artifact is base64 canonical CBOR; gateway derives `payload_hash = SHAKE256(artifact)` | `stardome-sead-gateway-private/internal/handler/edge.go` (`HandleIngest`, `decodeArtifact`, `calculatePayloadHash`) |
| Route table (`POST /ingest`, `POST /pin`, `GET /cid/`, `POST /verify`, `POST /disclosure/request`) | `stardome-sead-gateway-private/internal/server/server.go` (`registerRoutes`) |
| `POST /pin` body `{artifact(hex), auth_token}` → `{cid, payload_hash, status:"pinned"}`; proxies to pin-service | `stardome-sead-gateway-private/storage/storage.go` (`HandlePin`) |
| Only the raw `stardome_attestation` CBOR is pinned; tree/proof are the integrator's | `stardome-ipfs/README.md` ("What gets pinned to IPFS") |
| Direct node pin path `POST /api/v0/add` with Bearer token | `stardome-ipfs/SETUP.md` §4.1 |
| `tree_cid` (field 96) on `edge_commit_body`; resolution path; optional/non-identity | `stardome-cbor-schemes/sead_v1.4.0.cddl` (field 96 + "Semantic use of tree_cid") |
| `tree_cid` is specified but not implemented | `ai_strix_halo_setup/hindsight-records/stardome-sead-private/14-token-signing-key-per-edge-delegation.md` (`implemented: false`; absorbed from the never-PR'd `feat/add-attestation-tree-cid`) |
| Broker is a reference, not a dependency | `stardome-sead-broker-private/README.md` ("Integrator Guidance") |

## Goals / Non-Goals

- **Goals:** one linear, copy-pasteable runtime-ops section an integrator can
  follow after their firmware produces an attestation; every endpoint, auth
  header, body field and response stated; the two traps (POST the artifact not
  the hash; the tree is not pinned) called out inline.
- **Non-Goals:** no changes to tooling, gateway, or schema; do not re-document
  deployment (Steps 1–4 already cover it) — link to them; do not document the
  broker's internal API (that is the broker README's job).

## Decisions

- **Placement: a new `## Step 5` in `README.md`**, immediately after
  "Step 4 — IPFS pinning" and before the "Git workflow" section. The README is
  already the integrator-facing deployment guide; the runtime contract is its
  natural continuation. (Alternative — a separate `docs/runtime-ops.md` — was
  rejected: the README is the entry point integrators actually read, and the
  section is short enough not to bloat it.)
- **Order = commit → pin → store.** Matches the natural dependency (the commit
  binds the `payload_hash`; the pin records the `payload_hash → CID` mapping;
  the source data is bound by the same `payload_hash`/`merkle_root`). State that
  the three are independent and each retryable.
- **Commit step states the artifact, not the hash.** The single most common
  integrator error is assuming they POST the hash. The section must say: you POST
  the base64 canonical-CBOR artifact; the gateway derives
  `payload_hash = SHAKE256(artifact)`; an optional `payload_hash` field is a
  cross-check only (`ERR_INVALID_BODY` on mismatch).
- **Pin step documents both paths**, gateway `/pin` as primary (SEAD-integrated)
  and direct `/api/v0/add` as the node-level equivalent, and repeats the
  "only the attestation CBOR is pinned" fact.
- **Tree pinning is a separate, clearly-optional subsection (5.4)** documenting
  `tree_cid` (field 96) as **specified but not yet implemented**, so the concept
  is captured without overstating current behaviour. This is the item the
  integrator's memory flagged; the schema field exists, the producer does not.
- **Broker framing note** up front: the broker is a reference implementation, not
  a dependency; production firmware implements the equivalent tasks itself.

## Exact text to insert

Insert the following between the end of "Step 4 — IPFS pinning" (the `gen-token`
note block) and the `---` / `## Git workflow` section:

````markdown
## Step 5 — SEAD runtime operations (integrator)

Once your own firmware has produced a Stardome hardware attestation — the same
artifact the reference broker produces — you drive three runtime operations
against your SEAD deployment. They are independent (each can be retried on its
own); the natural order is **commit → pin → store**.

> **The broker is a reference, not a dependency.** The
> [stardome-sead-broker](https://github.com/Stardome-technology/stardome-sead-broker)
> mimics the host firmware attached to a real Stardome module so you can drive a
> module over UART from a laptop. Your production firmware implements the
> equivalent tasks itself; the operations below are the contract it must satisfy.

### 5.1 Commit the payload hash to your edge (via the gateway)

POST the attestation artifact to your edge node's **gateway**. The gateway is
the single public HTTPS entry point; you never talk to edge-service directly
(it is gRPC-only, on the internal network).

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://edge.example.com/ingest \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d '{
    "module_id":    "<hex>",
    "org_id":       "<hex>",
    "edge_id":      "<hex>",
    "artifact":     "<base64 canonical-CBOR stardome_attestation>",
    "payload_kind": "attestation"
  }'

# Response: 201 Created
# {
#   "receipt_id":       "<hex>",
#   "receipt_hex":      "<hex>",
#   "publish_deadline": <unix_epoch_sec>,
#   "status":           "accepted",
#   "payload_hash":     "<hex>"
# }
```

- **`artifact` is base64** of the raw `stardome_attestation` CBOR bytes. The
  gateway decodes it and derives `payload_hash = SHAKE256(artifact)` (32 bytes,
  hex) — the value committed to the SEAD DAG. **You do not send the hash**; the
  edge derives it. You *may* send `payload_hash` as a cross-check; if present it
  must match, or the request is rejected `ERR_INVALID_BODY`.
- **Auth:** a valid org auth token as `Authorization: Bearer` (the shared
  `SEAD_AUTH_SECRET`, or a CBOR org auth token). The token's `org_id` must match
  the body's `org_id` (org-boundary check).
- **`payload_kind`** defaults to `"attestation"`; `"message"` is the
  internal-messaging kind (raw bytes, not CBOR).
- The edge mints the authoritative receipt and drives the commit pipeline
  (`edge_commit` → sead-core → the frontier grows). Keep `receipt_id` and
  `payload_hash` for later lookup (`GET /receipt/{id}`,
  `GET /verification-package/{hash}`, `GET /chain-of-custody/{hash}`).

### 5.2 Pin the attestation to your IPFS node

Two equivalent paths — pick one:

- **Through the gateway (SEAD-integrated):** `POST /pin` with
  `{"artifact": "<hex>", "auth_token": "<token>"}` →
  `{cid, payload_hash, status:"pinned"}`. The gateway proxies to the pin-service
  over gRPC, which relays the token to IPFS as the Bearer header and records the
  `payload_hash → CID` mapping (resolvable via `GET /cid/{payload_hash}`). See
  [Step 4](#step-4--ipfs-pinning) for the full request/response.
- **Directly to the IPFS node:** `POST https://ipfs.<yourdomain>/api/v0/add`
  with `Authorization: Bearer <token>` (the node's nginx `auth_request`
  subrequest verifies the token against the gateway). See
  [stardome-ipfs](https://github.com/Stardome-technology/stardome-ipfs).

> **What is pinned:** only the raw `stardome_attestation` CBOR bytes. The Merkle
> tree and inclusion proof are **not** pinned by the SEAD pipeline — storing the
> tree is the integrator's responsibility. The verifier checks
> `merkle_root == commitment_root` without requiring the full tree.

### 5.3 Store the source data on your remote storage

The source data (the bytes the attestation commits to) lives on **your** remote
storage, not in SEAD. SEAD's `source-data-service` provides *controlled
disclosure* of it: a verifier requests disclosure through the gateway
(`POST /disclosure/request`), and the service releases the source data only to
authorized, org-bound requesters. Keep the source data addressable by the same
`payload_hash` / `merkle_root` so a verifier can bind it to the committed
attestation.

### 5.4 Optional — pin the Merkle tree and bind its CID to the commit

The Merkle tree is not pinned by the SEAD pipeline (5.2), but the schema
reserves a place to record its CID on the commit itself, so a verifier can
resolve it: `tree_cid` (**field 96**) on `edge_commit_body`, an optional
`tstr` carrying the IPFS CID (text form, e.g. CIDv1) of the tree produced
alongside the committed artifact.

- **Resolution path:** `payload_hash → edge_commit (field 3) → tree_cid
  (field 96) → IPFS retrieve of the tree bytes`.
- **Optional and non-identity:** absent means the tree was not pinned — a valid,
  unchanged state. `tree_cid` is metadata *about* the artifact the commit
  already binds via `payload_hash`; it is **not** a new identity object and must
  not be confused with `payload_hash`. `/verify` behaviour is unchanged by its
  presence or absence.
- **Status:** `tree_cid` is **specified** in
  [`sead_v1.4.0.cddl`](https://github.com/Stardome-technology/stardome-cbor-schemes/blob/main/sead_v1.4.0.cddl)
  (absorbed from the `add-attestation-tree-cid` change) but **not yet
  implemented** end-to-end — no producer sets it today. Until it is wired
  through, pin the tree under your own scheme and keep the CID alongside your
  source data.
````

## Risks / Trade-offs

- **Doc drift vs. the gateway.** The section restates the `/ingest` and `/pin`
  contracts; if those change, this section must change too. Mitigated by linking
  to Step 4 for the pin request/response rather than duplicating the full table,
  and by keeping the commit contract minimal (fields + the hash-derivation rule).
- **`tree_cid` status wording.** The field is in the schema but has no producer;
  the section says so explicitly so an integrator does not build against a
  non-existent behaviour. If `add-attestation-tree-cid` is later implemented,
  this subsection is the single place to update.
- **Cross-repo scope — decided (2026-11-28).** The main-flows knowledge
  (commit → pin → store) is **centralized in `stardome-sead`** (this change).
  The broker README is **not** a second home for it: it should only briefly
  explain what the broker is and how to use it, and link here for the runtime
  operations. No companion change is opened in the broker repo for this content.
