# Proposal: Remote module endorsement — on-wire reference for integrators

## Why

The SEAD enrollment procedure (README Step 3a) produces the module endorsement
signature with `stardome-client endorse` over a **local** USB-FTDI link to the
hardware module. That assumes the module is on the integrator's bench.

Once a module is mounted and connected to its production host, and both are no
longer reachable from the bench, the endorsement must be produced **remotely**:
the integrator's own host firmware relays the request to the module over the
integrator's network. From the module's perspective this is the same
`FLAG_SIGN` exchange `stardome-client` performs — no firmware change is needed.
What the integrator lacks is a **reference for the on-wire contract**: exactly
what bytes their firmware must build, send, and parse back.

Today that contract is only discoverable by reading `stardome-client`'s
`src/commands/cmd_endorse.cpp` and the `stardome-cbor-schemes` v1.0.0_0 CDDL
files. Documenting it is better than betting on the integrator reading the
code.

## What Changes

A new `docs/remote-endorsement.md` in `stardome-sead` that is a **reference,
not a guide**: it states what the firmware builds, calls, and gets back, and
leaves every placement/transport decision (where the request originates, what
network surface exposes it, retry/authorization policy) to the integrator.

The document covers:

- **Framing** — endorsement is one `FLAG_SIGN` request/response exchange over
  SWP; the returned bytes are byte-identical to bench-produced ones, so
  `gen-bootstrap org-genesis --attestation-file` and everything downstream are
  unchanged.
- **The request** — SWP frame flags `FLAG_SIGN (0x02) | FLAG_LAST_FRAME`,
  encoding `ENCODING_CBOR (0x04)`, and the exact `sign_request_payload`
  assembly: `[[bstr(org_id ‖ org_pk), bstr(not_before_8be ‖ not_after_8be)],
  true]`, including why the four SEAD fields are concatenated into two bstrs
  (tree scheme `1.0.0_0`, depth 3 → only three `leaf_source` slots) and that
  the timestamps are 8-byte big-endian for deterministic leaf content.
- **The response** — `FLAG_STARDOME_TREE (0x20)` CBOR tree (fragmented;
  reassemble until `FLAG_LAST_FRAME`), then `FLAG_STARDOME_ATTESTATION (0x04)`
  map `{1: pk_root, 2: merkle_root, 3: xmss_sig}`; error frames
  (`FLAG_SIGN_ERROR (0xC2)` / error classification, 1-byte code).
- **Parsing the attestation** — extracting `merkle_root` and `xmss_sig`, the
  two values `gen-bootstrap` consumes.
- **Reference implementation pointer** — `src/commands/cmd_endorse.cpp` in
  `stardome-client` (build → send → receive → parse).
- **A minimal verification note** — a remote-produced attestation from the same
  module and window must yield the same `merkle_root` as a bench-produced one.

Plus two minimal pointers: a sentence + link in README Step 3a, and a line in
`docs/module-endorsement.md`'s "Tooling note".

## Capabilities

### New Capabilities

None — documentation-only change (no spec-level behavior changes).

### Modified Capabilities

None.
