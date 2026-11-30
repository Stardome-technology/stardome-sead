# Remote module endorsement — on-wire reference

This document is a **reference** for an integrator whose own host firmware
replaces `stardome-client` as the UART peer of a Stardome hardware module, and
who needs to produce a module endorsement for a module that is no longer on the
bench — mounted and connected to its host, reachable only over the integrator's
own network.

It states exactly what the firmware must **build**, **call**, and **get back**
for the endorsement `FLAG_SIGN` exchange. It deliberately does **not** prescribe
where the request originates, how it is transported to the module, or any
retry/authorization policy — those are the integrator's design. The local
procedure this mirrors is README Step 3a (`stardome-client endorse`).

## What an endorsement is, on the wire

An endorsement is **one `FLAG_SIGN` request/response exchange** over the
sliding-window protocol (SWP). The module treats it exactly like any other
attestation request: it places the request's source data as leaves in its
Merkle tree, signs the root with its device-bound XMSS key, and returns the
attestation. No firmware change is needed, and the bytes returned remotely are
**byte-identical** to a bench-produced endorsement — so
`gen-bootstrap org-genesis --attestation-file` and everything downstream are
unchanged.

The reference implementation is `src/commands/cmd_endorse.cpp` in
[`stardome-client`](https://github.com/Stardome-technology/stardome-client)
(build → send → receive → parse). The wire contract below is what that code
implements.

## The request

Send one SWP frame:

| Field | Value |
|-------|-------|
| Flags | `FLAG_SIGN (0x02) \| FLAG_LAST_FRAME (0x01)` |
| Encoding | `ENCODING_CBOR (0x04)` |
| Payload | `sign_request_payload` (CBOR, below) |

### Assembling `sign_request_payload`

The payload is a CBOR **array** (v1.0.0 — the form the current firmware
supports):

```text
sign_request_payload = [[ bstr, bstr ], true]
```

where the two `bstr` entries are built from the four SEAD endorsement values
`org_id`, `org_pk`, `not_before`, `not_after`:

```text
bstr[0] = org_id ‖ org_pk                 ; concatenated bytes
bstr[1] = not_before_8be ‖ not_after_8be  ; each 8-byte big-endian
```

- **Why two bstrs, not four.** The four SEAD fields are placed as source-data
  leaves in the module's Merkle tree. The tree scheme in use,
  `stardome_attestation_tree_scheme_v1.0.0_0` (depth 3), has only **three**
  `leaf_source` slots (absolute leaf indices 12–14). Four separate entries
  would not fit, so `org_id`+`org_pk` are concatenated into one bstr and
  `not_before`+`not_after` into another. The verifier must know this
  concatenation to split the source data back into the original four fields.
- **Timestamps are 8-byte big-endian.** `not_before` and `not_after` are UNIX
  epoch seconds, encoded as 8-byte big-endian integers for deterministic leaf
  content. The verifier must reproduce this exact encoding.
- **`true`** requests that leaf hashes be included in the attestation response.

> **Schema version note.** The request is an **array** in v1.0.0
> (`sign_request_payload = [[+ bstr], bool, ? [+ bstr]]`) and a **map** in
> v2.0.0 (`stardome_attestation_request = {1: epoch, 2: previous_mark_w_hash,
> 3: nonce, 4: shcap_policy_id, 5: [+ bstr], 6: stardome_chain_data,
> 7: with_leaf_hashes, ? 8: host_time_claim}`). The current firmware supports
> only v1.0.0, so the array form above is the one to implement today; both
> schemes are public in
> [`stardome-cbor-schemes`](https://github.com/Stardome-technology/stardome-cbor-schemes)
> (`stardome_sign_request_scheme_v1.0.0_0.cddl` and
> `stardome_attestation_request_schema_v2.0.0.cddl`).

## The response

The module answers with **two** response frames, in order:

1. **`FLAG_STARDOME_TREE (0x20)`** — the Merkle tree, CBOR. It may be
   fragmented across multiple frames; reassemble the payload until a frame
   carries `FLAG_LAST_FRAME`.
2. **`FLAG_STARDOME_ATTESTATION (0x04)`** — the attestation, a CBOR map:

   ```text
   stardome_attestation = {
     1: bstr,   ; pk_root      — the module's XMSS public key
     2: bstr,   ; merkle_root  — the attestation tree's Merkle root
     3: bstr,   ; xmss_sig     — XMSS signature over the Merkle root
     ? 4: [+ bstr],  ; leaf_hashes (present because the request asked for them)
     ? 5: [+ bstr],  ; host_keys
     ? 6: [+ bstr],  ; stardome_validation_data
   }
   ```

   The schema is
   [`stardome_attestation_scheme_v1.0.0_0.cddl`](https://github.com/Stardome-technology/stardome-cbor-schemes/blob/main/stardome_attestation_scheme_v1.0.0_0.cddl).

   > **Schema version note.** The map keys above are the **v1.0.0_0** scheme
   > (`1`/`2`/`3`). A future attestation schema v2.0.0 changes the keys
   > (`1`=installation_id, `2`=xmss_pk, `4`=merkle_root, `5`=xmss_sig); the
   > parser must be updated at that point.

- **Error frames.** A device error comes back as an error-class frame
  (`FLAG_SIGN_ERROR (0xC2)` or the generic error classification), whose payload
  is a single binary byte error code. The firmware should classify the response
  flags and surface the error rather than parse it as a tree/attestation.

## Parsing the attestation

From the attestation map, extract the two values `gen-bootstrap` consumes:

- `merkle_root` (key `2`) — passed to `gen-bootstrap org-genesis` as
  `--module-merkle-root`.
- `xmss_sig` (key `3`) — passed as `--module-signature`.

`gen-bootstrap` also derives `module_id = SHAKE256(module_pk)` from `pk_root`
(key `1`) automatically, so the firmware only needs to return the raw
attestation bytes; it does not need to compute `module_id` itself.

## Verification invariant

An endorsement produced remotely from the **same module** and the **same
`not_before`/`not_after` window** must yield the **same `merkle_root`** as a
bench-produced one. This is a property of the wire contract: the Merkle root is
a deterministic function of the source-data leaves, which are the exact bytes
the request carries. If a remote-produced attestation does not match, the
request payload was not assembled byte-identically (most often the timestamp
encoding or the field concatenation).
