# Design: Remote module endorsement — on-wire reference

See `proposal.md` for the "why". This is a documentation-only change; there are
no specs. This document fixes the **placement**, the **sourcing** of every
claim, and the **scope** (what is in, what is deliberately out), so the
implementing bench has no ambiguity.

## Context

The on-wire contract for the endorsement `FLAG_SIGN` exchange is spread across
two repos and is only fully visible by reading code:

| Claim | Source of truth |
| --- | --- |
| Request frame flags `FLAG_SIGN (0x02) \| FLAG_LAST_FRAME`, encoding `ENCODING_CBOR (0x04)` | `stardome-client/include/stardome_flags.h`; `src/commands/cmd_endorse.cpp` (`swp_transport_send`) |
| `sign_request_payload = [[bstr(org_id ‖ org_pk), bstr(not_before_8be ‖ not_after_8be)], true]` | `stardome-client/src/commands/cmd_endorse.cpp` (`build_sign_request_payload`); `stardome-cbor-schemes/stardome_sign_request_scheme_v1.0.0_0.cddl` |
| Why two bstrs: tree scheme `1.0.0_0` (depth 3) has only three `leaf_source` slots (leaves 12–14) | `stardome-cbor-schemes/stardome_attestation_tree_scheme_v1.0.0_0.cddl` |
| Timestamps encoded 8-byte big-endian for deterministic leaf content | `stardome-client/src/commands/cmd_endorse.cpp` (`uint64_to_8be`) |
| Response 1 `FLAG_STARDOME_TREE (0x20)` CBOR tree, fragmented until `FLAG_LAST_FRAME` | `stardome-client/src/commands/cmd_endorse.cpp` (`receive_endorse_responses`); `stardome_flags.h` |
| Response 2 `FLAG_STARDOME_ATTESTATION (0x04)` map `{1: pk_root, 2: merkle_root, 3: xmss_sig}` | `stardome-cbor-schemes/stardome_attestation_scheme_v1.0.0_0.cddl`; `cmd_endorse.cpp` (`parse_attestation_fields`) |
| Error frames `FLAG_SIGN_ERROR (0xC2)` / error classification, 1-byte code | `stardome_flags.h`; `cmd_endorse.cpp` (`classify_stardome_response_flag`) |
| Reference implementation | `stardome-client/src/commands/cmd_endorse.cpp` |

## Goals / Non-Goals

- **Goals:** one reference an integrator can port from, stating exactly what
  their firmware must **build** (the SIGN payload), **call** (the SWP frame),
  and **get back** (tree + attestation, and how to parse them). Every flag,
  encoding, CBOR field and byte layout stated.
- **Non-Goals:** no guidance on *where* the request originates or *how* it is
  transported to the module (network surface, protocol, retry/authorization
  policy are the integrator's own design). No end-to-end flow. No changes to
  tooling, firmware, or schema. Do not re-document the local `stardome-client
  endorse` procedure (README Step 3a already covers it) — link to it.

## Decisions

- **Placement: a new `docs/remote-endorsement.md`**, linked from README Step 3a
  and `docs/module-endorsement.md`. A separate doc (not a README section) keeps
  the wire-level detail out of the deployment guide while staying reachable
  from it.
- **Scope: reference, not guide.** The document states the contract and stops.
  It deliberately does not prescribe a remote endpoint, a request/response
  envelope, retry semantics, or access control — those are the integrator's
  design. The only operational note kept is the verification invariant (same
  module + window ⇒ same `merkle_root`), because it is a property of the wire
  contract itself, not of the integrator's transport.
- **Versioning:** the document is written against the **v1.0.0_0** attestation
  schemes (the ones `stardome-client endorse` uses today). It notes the
  attestation map keys are v1 (`1/2/3`) and that a future v2.0.0 schema changes
  them, mirroring the existing note in `cmd_endorse.cpp`.
