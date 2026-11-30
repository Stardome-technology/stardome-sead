# Tasks: Remote module endorsement — on-wire reference

Design: `design.md`. Docs-only change.

## 1. New document

- [x] 1.1 Create `docs/remote-endorsement.md` covering: framing (one `FLAG_SIGN`
      exchange, bytes identical to bench); the request frame (flags, encoding);
      the exact `sign_request_payload` assembly (two-bstr concatenation, 8-byte
      big-endian timestamps, `true` leaf-hashes flag) and why; the response
      sequence (tree then attestation, fragmentation, error frames); parsing
      the attestation map (`1/2/3`); the reference-implementation pointer to
      `cmd_endorse.cpp`; and the same-module-same-window `merkle_root`
      verification invariant.
- [x] 1.2 Keep it a **reference**: no remote endpoint, no transport/retry/auth
      guidance, no end-to-end flow.

## 2. Pointers

- [x] 2.1 In `README.md` Step 3a, add one sentence + link to
      `docs/remote-endorsement.md` for a module reached over the integrator's
      network.
- [x] 2.2 In `docs/module-endorsement.md` "Tooling note", add one line pointing
      to `docs/remote-endorsement.md`.

## 3. Quality gate

- [x] 3.1 `openspec validate add-remote-endorsement-guide` passes (expect
      "Change ... is valid"; `skip_specs: true` in `.openspec.yaml`, zero
      deltas accepted).
- [x] 3.2 Verify the Markdown renders (headings, fenced blocks, links resolve).
- [x] 3.3 Commit on `feat/add-remote-endorsement-guide`, push, open MR (squash
      into `main` is human-gated per AGENTS.md — protected `main`). Archived
      on the feature branch before merge (`9568f65`).
