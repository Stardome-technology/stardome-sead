# Tasks: Integrator Runtime-Ops Guide

Design: `design.md` (contains the exact text to insert). Docs-only change.

## 1. README — Step 5 section

- [x] 1.1 In `README.md`, insert a new `## Step 5 — SEAD runtime operations (integrator)` section between the end of "Step 4 — IPFS pinning" and the `## Git workflow` section, using the exact text in `design.md` § "Exact text to insert".
- [x] 1.2 Verify the section renders: the `### 5.1`–`### 5.4` headings, the fenced `bash` block, and the `[Step 4](#step-4--ipfs-pinning)` anchor all resolve; no broken Markdown.
- [x] 1.3 Confirm the framing note ("the broker is a reference, not a dependency") and the two inline traps (POST the artifact not the hash; the tree is not pinned) are present verbatim.

## 2. Quality gate

- [x] 2.1 `openspec validate add-integrator-runtime-ops-guide` passes (expect "Change ... is valid"; `skip_specs: true` in `.openspec.yaml`, zero deltas accepted).
- [x] 2.2 Commit on `feat/add-integrator-runtime-ops-guide`, push, open MR (squash into `main` is human-gated per AGENTS.md — protected `main`). Merged as PR #50 (`bb8bcc5`).
