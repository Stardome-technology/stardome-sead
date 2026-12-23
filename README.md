# Stardome SEAD

**SEAD** — Stardome Edge Accountability DAG. A tamper-evident event
log for edge device accountability, built on XMSS post-quantum signatures.

This guide walks you through deploying a SEAD instance: generate keys,
start the stack, register your organization, authorize an edge, and
produce tokens for IPFS pinning.

## Architecture

- **gateway** — single public HTTPS entry point (Go). Terminates TLS, enforces
  auth, validates requests, and routes to the internal C++ services over gRPC.
  `auth-service` and `verifier-service` are collapsed into the gateway.
- **sead-core** — event store, DAG maintenance, org/edge key resolution (gRPC-only)
- **edge-service** — ingest, receipt, commit, and retrieval APIs (gRPC-only)
- **storage-gateway** — evidence artifact distribution (gRPC-only); IPFS pinning is now owned by the `pin-service`
- **pin-service** — Go gRPC service (`sead_rpc.Storage`) that owns the IPFS boundary. Replaces the storage-gateway's IPFS pin leg. Provides `AddToIPFS` and `RetrieveFromIPFS` RPCs. Edge-service pins via this service on `pin-service:50056`
- **source-data-service** — controlled disclosure of source data (gRPC-only)
- **gossip-node** — C2 sync observer (Go): native libp2p Gossipsub frontier
  dissemination + DHT/mDNS peer discovery + gRPC fetch/validate.

> **Go Gateway migration (phase 4.4):** the C++ services are **gRPC-only** and
> publish no public HTTP ports. They are reachable only on the internal
> `backend` network via the Go gateway. `auth-service` and `verifier-service`
> are collapsed into the gateway (no longer standalone services). Health is
> probed via `grpc.health.v1.Health`.

> **Sync transport (gossip):** the sync path is a **native libp2p Gossipsub
> mesh** via `gossip-node`. `gossip-node` runs its own libp2p peer (port 31002),
> publishes/subscribes frontiers on `sead-sync/{org}` topics, and
> fetches/validates events over gRPC (local sead-core + gateway). No HTTP/SSE
> in the sync path.

> **⚠️ Public port convention:** The published host port `30080` (gateway) is
> **standardized across all public deployments** and must not be changed in this
> compose file. If you need a different port, override it via environment
> variables or maintain your own copy of the compose file. The internal gRPC
> ports (`50051`–`50055`) are private to the stack and can be freely customized.

## Public ports to open

For an integrator deploying this stack, these are the **public** host ports that
must be reachable from outside (open in the firewall / cloud security group):

- **`30080/tcp`** — gateway HTTPS API (all public endpoints: event store, org/edge
  key resolution, cross-org event fetch, ingest, receipts, verification)
- **`31002/tcp`** — gossip-node libp2p peer. The sync mesh dials
  peer nodes on this port (`/ip4/<ip>/tcp/31002`). Must be reachable between
  nodes for cross-node frontier dissemination + event fetch.

All other service ports (`50051`–`50055`) are **private** to the Docker network
and should **not** be exposed publicly. If you only need local access, you can
leave `30080` closed to the internet and reach it via `localhost`.

The services run on two networks: `backend`, internal, with no route out of
the host, and `public`, which only pin-service, gossip-node and the gateway
join. CI fails unless production publishes exactly `30080` and `31002`, binds
neither to `127.0.0.1`, keeps `backend` internal, turns gossip-node's mDNS off
and has the gateway verify its peers' TLS. Who reaches each port, the exposure
postures, a reverse proxy in front of the gateway and the state of `/metrics`
are in [docs/setup-vps.md, "Network exposure"](docs/setup-vps.md#2-network-exposure).

---

## Step 1 — Generate keys

Run on a **secure, offline laptop**. A deployment uses **three** keypairs:

| Key | Signs | Where it lives |
|-----|-------|----------------|
| **org** | org genesis, edge authorizations, token-key authorizations, revocations | the offline laptop only — never a server |
| **edge** | `edge_commit` DAG signatures | one edge host, its own |
| **token** | per-pin auth tokens | one edge host, generated for that edge alone |

The org signing key is the root of trust — never commit it to git, and never
send it anywhere but the offline laptop that signs with it. Since the
token-key cutover (`sead_v1.4.0`) the edge holds **no** org key: auth tokens
are signed by the per-edge token key, so the org root never leaves the
laptop ([Token-key cutover](docs/token-key-cutover.md)).

```bash
# Pull the keygen image (public, no auth needed)
docker pull ghcr.io/stardome-technology/stardome-sead/keygen:latest

# Generate an organization keypair (root of trust: genesis + authorizations)
# --oid 0x12 = XMSS-SHAKE256_20_256 — the DAG signing scheme (tool default)
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --label org --oid 0x12

# Generate an edge DAG signing keypair (the edge signs its commits)
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --label edge --oid 0x12

# Generate a token keypair for each edge (the edge signs its per-pin auth tokens)
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --label token --oid 0x12

# See all supported OIDs and options
docker run --rm ghcr.io/stardome-technology/stardome-sead/keygen --help
```

> **OID:** software DAG keys (org, edge and token) must use **`0x12`**
> (`XMSS-SHAKE256_20_256`, the default). `0x05` (`XMSSMT-SHA2_40/8_256`) exists
> only for hardware-attestation compatibility and is produced by the modules
> themselves — never use it for org/edge keys. Keys with any other OID are
> rejected by sead-core.

Each run prints `ID`, `SECRET_KEY`, and `PUBLIC_KEY` in hex. Save these
values — you will need them for configuration and bootstrap.

> **Note:** `--label` is just a printed annotation (e.g. `── Label: org ──`).
> The actual `ID`, `SECRET_KEY`, and `PUBLIC_KEY` lines are always hex
> strings regardless of the label you choose. `--label` does not affect
> the key material. All tools (`gen-bootstrap`, `gen-token`, `endorse`)
> expect these hex values, not the label text.

### Software signer

The `--oid 0x12` above is the **DAG signing** OID — it keys the org, edge,
and token keys only. The **software signer** (remote attestation signer) is
a **different trust class** and is **not** created by this step:

- Its transmitted public-key **identity OID is `0xF001`**. The crypto
  underneath is still XMSS-SHAKE256_20_256 (`0x12`) — only the pk's OID
  prefix carries the `0xF001` identity tag (the identity-prefix shim) —
  and its attestation schema is **2.0.1**.
- Genesis accepts `0xF001`-pk endorsements (like hardware module
  endorsement `0x05`) and rejects DAG-internal `0x12` — the two classes
  never mix.
- Signer keys come from the signer's own `keygen --software-signer`, not
  from the commands above; a software signer is never an org/edge DAG key.
  The signer's genesis step is **self-endorsement** (`0xF001`, its own SK),
  distinct from hardware **module endorsement** (`0x05`).

The signer is a sign-only service (`POST /v1/sign`, `GET /v1/identity`,
`GET /v1/health`): see
[`stardome-sead-remote-signer`](https://github.com/Stardome-technology/stardome-sead-remote-signer)
and its
[integrator guide](https://github.com/Stardome-technology/stardome-sead-remote-signer/blob/main/docs/integrator-guide.md)
(§5 covers `0x12` vs `0xF001` in full).

<a id="xmss-key-state-persistence-org-and-edge-keys"></a>

### XMSS key state persistence (edge **and** token keys)

XMSS is a **one-time** signature scheme: every signature burns the leaf index
embedded in the secret key, and reusing a leaf for two different messages
breaks the scheme. Both signing keys used by `edge-service` — the **edge** key
(`edge_commit` signatures) and the per-edge **token** key (auth/pin tokens) —
therefore persist their full signer state (the one-time index **and** the
advanced secret-key buffer, which carries the tree-authentication state) to the
`key_index` table in `/data/edge.db` after every signature, before the
signature is released. After any restart the signers resume from that stored
state and continue at the next unused leaf.

Consequences for operations:

- **`edge.db` is key material.** The `edge_data` volume holding `edge.db`
  must be treated with the same care as the keys themselves. It is
  deliberately **excluded** from `scripts/backup_databases.sh` — a stale
  `edge.db` backup is dangerous, so no routine backup restores it (see
  [Volumes](#volumes)).
- **Losing `edge_data`, or restoring a stale `edge.db` backup, is a
  key-rotation event** for both the edge and the token key — not a
  re-provisioning step. If the volume is lost, revoke the edge and issue new
  keys (edge revocation, then a new `edge_authorization` and a new
  `token_signing_key_authorization`), as
  [docs/replace-lost-node-runbook.md](docs/replace-lost-node-runbook.md)
  describes, instead of reusing the old ones from a reset index. `edge_data` is
  declared `external: true`, so `docker compose down -v` no longer deletes it — that
  is the point of the per-service layout — but `-v` still destroys the other
  three databases (see [Volumes](#volumes)).
- **Releases before `sead_v1.4.0`: the org key too.** Before the
  [token-key cutover](docs/token-key-cutover.md), edge-service signed auth
  tokens and the replication endpoint catalog with the **org** key, and kept
  that key's signer state in `edge.db`.
  On those releases, losing `edge_data` or restoring a stale `edge.db` is a
  key-rotation event for the org key as well: rotate it as
  [docs/org-key-rotation.md](docs/org-key-rotation.md) describes.
- Deployments that published commits **before** state persistence existed must
  be seeded or rotated first (the `edge-index-audit` tool in the
  `stardome-sead-private` repo audits published leaf indices per key and can
  seed the store; if auditing or seeding is impossible, rotate).
- Domain split: the private development compose files run with
  `--fake-signing` (throwaway dev keys, persistence irrelevant); this repo's
  production Compose files (`compose.yaml` with `compose.production.yaml`)
  sign for real and rely on the persistence described here, and so does
  `compose.development.yaml`, which never adds `--fake-signing`.

---

## Step 2 — Deploy the stack

### Prerequisites

- A host prepared as the
  [node playbook's README](https://github.com/Stardome-technology/stardome-sead-node-playbook/blob/v0.1.0/README.md)
  describes: Docker Engine with the Compose plugin, the firewall, the
  [host directories](https://github.com/Stardome-technology/stardome-sead-node-playbook/blob/v0.1.0/README.md#directories)
  the stack mounts, and the gateway's TLS certificate, with its issue and
  renewal. This guide doesn't repeat those steps. UFW alone doesn't filter
  the published ports: see
  [docs/setup-vps.md, "Exposure postures"](docs/setup-vps.md#23-exposure-postures).
- The key values from Step 1

### Install on a fresh host

> **Recommended path: the node playbook.** The
> [`install` role of stardome-sead-node-playbook](https://github.com/Stardome-technology/stardome-sead-node-playbook/blob/v0.1.0/README.md#install)
> performs these steps from a pinned commit of this repository, and the
> `update`/`rollback` roles carry a node through image updates. The manual
> procedure below stays the reference for what the playbook automates and
> for hosts the playbook cannot prepare; once the playbook covers
> enrollment end to end, these manual steps move to a dedicated doc.

On a host that meets the prerequisites, in this order:

1. Clone this repository and copy `.env.example` to `.env` in the clone.
   Leave `COMPOSE_PROFILES` commented out: edge-service starts only after
   enrollment, in step 7. Uncomment `GATEWAY_HEALTH_BACKENDS` instead, so the
   gateway's health check leaves edge-service out until then; see the note
   under [Start](#start).
2. Fill in `.env` as [Configure](#configure) shows.
3. Write edge-service's key files as [Key files](#key-files) describes, on
   edge hosts only.
4. Write the gateway's secrets to files, as
   [Gateway secrets](#gateway-secrets) describes, including
   `GATEWAY_METRICS_TOKEN`, so `/metrics` answers only with the token.
5. Check that the gateway's certificate and key are in `./secrets/` as
   `server.crt` and `server.key`, as the
   [`gateway_tls` section of the node playbook's README](https://github.com/Stardome-technology/stardome-sead-node-playbook/blob/v0.1.0/README.md#gateway_tls)
   describes ([Container hardening](#container-hardening)). That section is
   the single source for the key's owner, group and mode; when you placed
   the key by hand (a self-signed certificate, for instance), check it
   before the first `up` — a key the gateway cannot read makes it
   crash-loop with `permission denied`:

   ```bash
   stat -c '%U:%G %a' secrets/server.key   # must match the gateway_tls values
   ```

   The gateway
   terminates TLS itself on `30080`, and the Compose files add no TLS front;
   see the "Gateway TLS" note under [Start](#start) and
   [docs/setup-vps.md, "Reference configuration"](docs/setup-vps.md#21-reference-configuration).
6. Create the `edge_data` volume, start the stack and check it, as
   [Start](#start) describes. Every service it starts reports healthy, and
   gossip-node, which has no health check, runs; edge-service is not started
   yet.
7. Enroll the org and the edge as [Step 3](#step-3--bootstrap-genesis)
   describes. It ends by setting `COMPOSE_PROFILES=edge` in `.env` and
   starting edge-service ([3d](#3d--bring-up-edge-service)).

### Compose files

| File | Use |
|------|-----|
| `compose.yaml` | Base file with every service; always combined with one overlay below |
| `compose.production.yaml` | Overlay that runs the pre-built images from ghcr.io |
| `compose.development.yaml` | Overlay that builds the images from local source checkouts (`SEAD_SOURCE_DIR`, `SEAD_GATEWAY_SOURCE_DIR`), logs at debug level, publishes the gRPC ports on `127.0.0.1`, turns gossip-node's mDNS on and lets the gateway accept self-signed peer certificates; it signs with real XMSS keys like production |
| `compose.relay.yaml` | Standalone file for a relay-only bootstrap peer (gossip-node alone) |

How the images on ghcr.io are tagged, and which image reference a node pins,
are set in [docs/image-tags.md](docs/image-tags.md).

All of them set the project name `stardome-sead`, so the per-service volumes
(`stardome-sead_sead_core_data`, `stardome-sead_pin_data`,
`stardome-sead_sourcedata_data`) carry over from earlier deployments, and with
them the XMSS key indices in `edge.db` — which now lives on its own `edge_data`
volume (see [Volumes](#volumes)). `.env.example` sets `COMPOSE_FILE=compose.yaml:compose.production.yaml`,
so with it copied to `.env` a plain `docker compose up -d` in the clone uses the
production pair. With a required variable (marked **†** in the
[configuration reference](#configuration-reference)) unset or empty, every
`docker compose` command stops before starting anything and names it.

### Volumes

Each service keeps its database on its own named volume — no service shares
another's volume:

| Volume | Service | Database |
|--------|---------|----------|
| `sead_core_data` | sead-core | `/data/sead.db` |
| `edge_data` | edge-service | `/data/edge.db` |
| `pin_data` | pin-service | `/data/pin-service.db` |
| `sourcedata_data` | source-data-service | `/data/sourcedata.db` |

`edge_data` is special: it is declared `external: true` with the fixed name
`stardome-sead_edge_data`, so Compose never creates and never removes it.

- **Create it before the first `up`** on a fresh node or after running
  `scripts/migrate_volumes.sh` on an existing one:
  `docker volume create stardome-sead_edge_data`. If it is missing, `up`
  fails with "external volume not found" before edge-service starts. That
  fail-loud behavior is intended: an empty `edge.db` would make the edge
  sign from index 0, reusing spent XMSS leaves — a missing volume must stop
  the stack, never start it empty.
- **Never restore a stale `edge.db` into it.** Losing `edge_data` or
  restoring a stale `edge.db` backup is a key-rotation event — see
  [XMSS key state persistence](#xmss-key-state-persistence-org-and-edge-keys).
- **⚠️ Do not run `docker compose down -v` on a deployed node.** It deletes
  the three project-scoped volumes — `sead_core_data`, `pin_data` and
  `sourcedata_data` — along with every database in them. `edge_data`
  survives `down -v` precisely because it is external, but there is no
  routine operation that needs `-v`. The one exception is removing a node
  for good, after every node has accepted its edge revocation:
  [docs/remove-node-runbook.md](docs/remove-node-runbook.md).
- `scripts/backup_databases.sh` backs up `sead.db`, `sourcedata.db` and
  `pin-service.db` to a host directory (`BACKUP_ROOT`, default
  `/var/backups/sead`) after a WAL checkpoint and verifies each copy with
  `PRAGMA integrity_check`. It enumerates that explicit list and refuses to
  touch `edge.db` — by construction, not by convention. What it covers,
  what it excludes and why, and where it writes:
  [docs/backup-runbook.md](docs/backup-runbook.md).
- `scripts/migrate_volumes.sh` moves data off the old shared `sead_data`
  volume into this layout: checkpoint, copy, verify (integrity + row counts),
  and only then rename the old `edge.db` to `edge.db.migrated` — nothing is
  deleted, and a rollback fails loudly instead of using stale files. Run it
  with `--dry-run` first. It also copies edge-service's high-water mark
  `edge.db.hwm` beside `edge.db` when the node has one. The full procedure
  for updating a deployed node — verify the working tree, pull, `down`,
  create volumes, change owners, migrate, `up -d`, verify — is
  [docs/update-runbook.md](docs/update-runbook.md).
- A node retired for good is revoked on every node first, and only then
  stopped and its volumes and key files deleted:
  [docs/remove-node-runbook.md](docs/remove-node-runbook.md).
- Adding, retiring, or re-addressing a node in the org's **replication
  endpoint catalog** is a catalog re-assertion — it changes no keys and
  revokes nothing:
  [docs/replication-node-catalog.md](docs/replication-node-catalog.md).
- A node whose host, disk or `edge_data` volume is lost is replaced by a new
  node with a new edge key, never by restoring `edge.db`:
  [docs/replace-lost-node-runbook.md](docs/replace-lost-node-runbook.md).

### Configure

Write edge-service's three key files as [Key files](#key-files) describes,
then create a `.env` file with your IDs, the key files' paths and the other
values:

```bash
cat > .env << EOF
EDGE_ORG_ID=<org_id_hex>
EDGE_ID=<edge_id_hex>
# Paths to the key files, absolute or relative to the clone
EDGE_SIGNING_KEY_FILE=./keys/edge_signing_key.hex
EDGE_TOKEN_SIGNING_KEY_FILE=./keys/token_signing_key.hex
EDGE_TOKEN_PUBLIC_KEY_FILE=./keys/token_public_key.hex
# Gateway auth (required in production — see the gateway README)
SEAD_AUTH_SECRET=<shared-secret>
# gossip-node (C2 sync observer): this node's own org + orgs it observes.
GOSSIP_ORG_ID=<org_id_hex>            # same value as EDGE_ORG_ID
GOSSIP_OBSERVE_ORGS=<other_org_id_hex>,<another_org_id_hex>
GOSSIP_BOOTSTRAP=/ip4/<peer-ip>/tcp/31002/p2p/<peerid>
# This node's reachable multiaddr (required)
GOSSIP_ADVERTISE=/ip4/<public_ip>/tcp/31002
EOF
```

### Key files

edge-service reads its three keys from host files that Compose mounts as
secrets under `/run/secrets/` in the container, and gets only their paths on
its command line. No key appears in the container's command, arguments or
environment, so `docker inspect` of edge-service shows none.

| Variable | The file it names holds |
|----------|-------------------------|
| `EDGE_SIGNING_KEY_FILE` | the edge key's `SECRET_KEY` |
| `EDGE_TOKEN_SIGNING_KEY_FILE` | the per-edge token key's `SECRET_KEY` (signs auth tokens) |
| `EDGE_TOKEN_PUBLIC_KEY_FILE` | the per-edge token key's `PUBLIC_KEY` |

Since the token-key cutover (sead_v1.4.0) the edge holds **no org key** —
auth tokens are signed by a per-edge token key; see [Token-key cutover](docs/token-key-cutover.md).

- **Bare hex.** Each file holds one key as hex on one line: the value alone,
  without its `SECRET_KEY` or `PUBLIC_KEY` label. A trailing newline is fine.
- **Owner and mode.** edge-service runs as `sead`, uid and gid `10001`, and
  must be able to read each file. Each file has mode `0400`. Its owner
  depends on the platform:
  - **Native Docker Engine on Linux** keeps the host file's owner on a
    bind-mounted secret, so each file must be owned by `10001:10001`:
    `sudo chown 10001:10001 keys/*.hex && sudo chmod 0400 keys/*.hex`. Only
    root and the container can then read the files. You don't need to read
    them back after writing them. With the files owned by you instead,
    edge-service fails to read them with `EACCES` and exits. With rootless
    Docker or `userns-remap`, the container's uid and gid map to other ids on
    the host: give each file the host ids that `10001` maps to. Images before
    `v0.1.0` ran edge-service as uid `100` and gid `101`: on a node set up
    with them, the migration in
    [Moving a node to the v0.1.0 user](#moving-a-node-to-the-v010-user)
    changes the owner, in the same step as the switch to the `v0.1.0`
    images.
  - **Docker Desktop** shows a mounted file to the container as owned by the
    container's user, so files owned by the user who runs `docker compose`
    work: `chmod 0400 keys/*.hex`.

  Outside Swarm mode, Compose ignores `uid`, `gid` and `mode` in the long
  `secrets` syntax, with a warning, so set the owner and mode on the host.
- **Location.** Keep the files outside `./secrets/`, which the gateway
  mounts. `.gitignore` ignores `keys/` in the clone.
- **Failure.** With a file unreadable or empty, edge-service exits at start
  without its keys, since Compose doesn't pass the inline `--signing-key`,
  `--token-signing-key` and `--token-public-key` flags it would fall back to.

> **What a stolen or exposed edge host gives away.** From `sead_v1.4.0`, an
> edge host holds that edge's **edge key** and **token key**, in the key files
> and in `edge.db`. Whoever takes them can sign commits and auth tokens as that
> edge, but not as the org. Revoking the edge on every node ends both keys:
> follow [docs/replace-lost-node-runbook.md](docs/replace-lost-node-runbook.md)
> to put a new node in its place, or
> [docs/remove-node-runbook.md](docs/remove-node-runbook.md) to retire it.
>
> **A node enrolled before the [token-key cutover](docs/token-key-cutover.md)**
> may still hold the **org key's** row, secret key included, in `edge.db`, even
> after its update. If such a host is lost or exposed, also rotate the org key
> as [docs/org-key-rotation.md](docs/org-key-rotation.md) describes.

> **Key env for the gossip sync** — `GOSSIP_ORG_ID` configures the
> `gossip-node` C2 observer (its own org, always observed). `GOSSIP_OBSERVE_ORGS`
> enables cross-node sync: the node subscribes to each listed org's
> `sead-sync/{org}` topic and publishes frontiers for it. Observation is
> **unilateral** — no publisher consent needed, so each node simply lists the
> orgs it wants to verify for. `GOSSIP_BOOTSTRAP` lists the other nodes'
> libp2p multiaddrs (`/ip4/<ip>/tcp/31002/p2p/<peerid>`); the DHT also
> discovers peers through them, and in development mDNS finds peers on the same
> subnet. On **Internet-facing** edges also set
> `GOSSIP_ADVERTISE=/ip4/<public_ip>/tcp/31002` — without it the node advertises its
> container IP and every peer dial fails ("no good addresses" / "dial to self") — and
> keep `GOSSIP_IDENTITY_KEY_FILE` **inside** `/data/gossip-keys`, the directory
> mounted from `GOSSIP_IDENTITY_DIR` (`/data/gossip-keys/gossip-identity.key`); a path
> outside it regenerates the PeerId on every container recreate and invalidates every
> published bootstrap multiaddr. See [Gossip identity key](#gossip-identity-key).

> **How a node finds the orgs it observes — four layers.** SEPARATE **networking** from
> **SEAD authority**. There are four distinct layers; the first two are transport, the last
> two are SEAD accountability. Do not conflate them:
>
> 1. **Reachability** — "Can I reach *any* SEAD participant?" Mechanisms: a direct IP,
>    a static peer, DNS, a relay/rendezvous point, or mDNS. This is purely networking; it
>    carries no organization meaning.
> 2. **Bootstrap** — "Can I enter the mesh?" Mechanisms: a bootstrap peer
>    (`GOSSIP_BOOTSTRAP`), a DHT server, or a relay-only node. Still purely networking.
> 3. **Catalog** — "Which nodes legitimately represent Org X?" Answer: the organization's
>    **replication endpoint catalog** — an org-signed DAG event
>    (`replication_endpoint_catalog`, event_type 60) that each org publishes to assert its
>    own replication nodes. SEAD authority begins here.
> 4. **Membership** — "Can those nodes be trusted as Org X?" Answer: the DAG — org genesis,
>    edge authorization, and the catalog's own signature chain. SEAD authority.
>
> **The catalog is authoritative for membership discovery but is NOT a first-contact
> mechanism.** It cannot bootstrap from zero knowledge. A participant must first obtain
> connectivity to *at least one* reachable SEAD node through a transport-level mechanism
> (static bootstrap, DNS, mDNS, DHT, rendezvous, or relay); only *then* can it retrieve the
> organization catalogs and resolve authorized replication membership. **Bootstrap
> establishes connectivity; catalogs establish authority.**
>
> - **To be discoverable**, an org's operator must publish a catalog listing their nodes
>   (node_id + reachable addresses). This is an org decision, like authorizing an edge — it
>   is never inferred from the mesh. To add, retire, or re-address a listed node, the org
>   re-issues the catalog: [docs/replication-node-catalog.md](docs/replication-node-catalog.md).
> - **To bootstrap**, a node only needs *one* reachable peer (`GOSSIP_BOOTSTRAP`, mDNS, DHT,
>   relay, rendezvous, or static config) to reach the mesh, then it can retrieve the observed
>   orgs' catalogs and frontiers.
> - The bootstrap peer can be shared out-of-band by any means (IP, DNS, a partner's node) — it
>   does **not** have to be published in the SEAD DAG. The **catalog** is what makes an org's
>   nodes *authoritatively* discoverable.
> - **Which transport to use is up to you.** Choose the reachability/bootstrap mechanism best
>   suited to your deployment: a relay or rendezvous point for roaming or NAT-trapped agents,
>   DNS records as a public entry point, static seeds among nodes you operate, mDNS on a
>   trusted LAN, or plain direct IP. **None of these transport choices confer or require org
>   trust — catalogs do.**
> - A relay or rendezvous point only provides layers 1–2. It is a safe, purely-transport
>   entry that relays no org content and cannot forge org-signed events; it may only affect
>   availability (relaying or withholding gossip), never integrity.
> - **Bootstrap vs. catalog membership is an integrator decision.** A node you share as an
>   entry point is a value you **MAY** let a partner organization use for bootstrapping — it
>   is **not** assumed to be part of the catalog set and publish flow. It may or may not be,
>   depending on your choice: you can keep a **static bootstrap node** and update the
>   frontier-dispatching nodes over time via catalogs, or use the same node(s) for both. The
>   two roles are independent.
>
> **Trust model:** bootstrapping is *transport only* — dialing a peer does not
> mean trusting its org. Trust comes from the DAG (org genesis → edge
> authorization → XMSS signatures), never from who you dialed. A bootstrap peer
> can relay or withhold gossip (availability), but it cannot forge org-signed
> events (integrity). Only catalog-listed, org-signed endpoints are
> authoritative for an org's membership.

> **Cross-node sync (DAG-native auth replication)** — when a node observes
> another org, foreign `edge_commit` events are validated only **after** their
> authorization graph (`edge_authorization` → `org_genesis`) is replicated to
> the local `sead-core`. `gossip-node` recursively fetches these dependencies
> (via the events' `dependency_refs` field, with indexed fallback for events
> without explicit refs), submits them in topological order, and holds events
> that await dependencies until they resolve. There is **no trusted-sync
> bypass**: every foreign event still passes sead-core's normal
> signature-verification path. Genuinely invalid events are rejected and
> dropped, never retried.

### Gateway secrets

From `v0.1.0`, the gateway reads each of its secrets from a file when its
`*_FILE` variable is set: `SEAD_AUTH_SECRET_FILE`, `GATEWAY_METRICS_TOKEN_FILE`,
`GATEWAY_EDGE_TOKENS_FILE` and `GATEWAY_PEER_TOKEN_FILE`. Set them instead of
the inline variables, so no secret shows in `docker inspect` of the gateway.

- **Location.** Write each file under `./secrets/`, which Compose mounts
  read-only at `/etc/gateway/certs`, and set its variable to the container
  path, such as `/etc/gateway/certs/sead_auth_secret`. A `*_FILE` variable wins
  over its inline one, and with its file unreadable the gateway fails at
  start rather than falling back.
- **Owner and mode.** The gateway runs as `sead`, uid and gid `10001`. On
  native Docker Engine on Linux, each file is owned by `10001:10001` at mode
  `0400`; on Docker Desktop, by you, at mode `0400`, as for
  [Key files](#key-files).
- **`GATEWAY_METRICS_TOKEN`.** Set it on every node. Without it, with gateway
  authentication on, `/metrics` answers `404`; with it, `/metrics` answers
  only a request that sends it as `Authorization: Bearer <token>`, and `401`
  to any other; see
  [docs/setup-vps.md, "`/metrics`"](docs/setup-vps.md#25-metrics).

For a new node, generate the two secrets every node needs, then set their
variables in `.env` and empty the inline `SEAD_AUTH_SECRET` there:

```bash
mkdir -p secrets
openssl rand -hex 32 > secrets/sead_auth_secret
openssl rand -hex 32 > secrets/gateway_metrics_token
# Native Docker Engine on Linux:
sudo chown 10001:10001 secrets/sead_auth_secret secrets/gateway_metrics_token
sudo chmod 0400 secrets/sead_auth_secret secrets/gateway_metrics_token
# Docker Desktop:
# chmod 0400 secrets/sead_auth_secret secrets/gateway_metrics_token
```

```bash
# .env
SEAD_AUTH_SECRET=
SEAD_AUTH_SECRET_FILE=/etc/gateway/certs/sead_auth_secret
GATEWAY_METRICS_TOKEN_FILE=/etc/gateway/certs/gateway_metrics_token
```

The `curl` examples in this guide read the secret from `$SEAD_AUTH_SECRET` in
your shell: set it from the file, such as
`SEAD_AUTH_SECRET="$(sudo cat secrets/sead_auth_secret)"`.

### Gossip identity key

See the list of [public bootstrap and Stardome orgs](https://gist.github.com/stefanopier/0c6f9c8fc75bcc0f1b109a4158efa1c9)


gossip-node's libp2p identity key, `gossip-identity.key`, fixes the node's
PeerId, which other nodes hardcode in `GOSSIP_BOOTSTRAP` and which the org's
replication endpoint catalog publishes. Compose bind-mounts the host
directory `GOSSIP_IDENTITY_DIR` at `/data/gossip-keys`, in `compose.yaml`
and in `compose.relay.yaml`. The key lives only in that host directory, not
in a named volume, so `docker compose down -v` leaves it in place.

`GOSSIP_IDENTITY_DIR` defaults to `/var/lib/sead/gossip-keys`, an absolute
path, so every user who runs `docker compose` mounts the same key. Earlier
versions defaulted to `~/.sead/gossip-keys`, which the shell expands to the
`$HOME` of the user who runs `docker compose`. `sudo` sets `HOME=/root`, so
`sudo docker compose up -d` mounted `/root/.sead/gossip-keys` instead, where
gossip-node found no key, generated a new one, and the PeerId changed.

On a fresh node, gossip-node creates the key on its first start. On a node
that already has a PeerId, **copy the key once, before the first `up` with
this version.** This applies to every relay that runs `compose.relay.yaml`
as much as to every SEAD node: a relay's PeerId is the bootstrap anchor that
other nodes hardcode, so a relay that generates a new key cuts off every
node that dials it.

1. Find the current key. With `GOSSIP_IDENTITY_DIR` unset, it is
   `gossip-identity.key` in `~/.sead/gossip-keys` of the user who ran
   `docker compose`, such as `/home/ubuntu/.sead/gossip-keys`, and not
   `/root/.sead/gossip-keys`, even when you run the next steps under `sudo`.
   With `GOSSIP_IDENTITY_DIR` set in `.env`, it is in that directory.
2. Copy it, keeping its owner, mode and bytes:

   ```bash
   sudo mkdir -p /var/lib/sead/gossip-keys
   sudo cp -a /home/ubuntu/.sead/gossip-keys/gossip-identity.key /var/lib/sead/gossip-keys/
   ```

   Copy the file as it is, with `cp -a`: never decode, re-encode or rewrite
   it. It holds 68 bytes, a protobuf-encoded Ed25519 private key, and any
   other content gives a different PeerId or none.
3. Check it:

   ```bash
   sudo stat -c '%u:%g %a %s' /var/lib/sead/gossip-keys/gossip-identity.key
   # → 10001:10001 600 68   images from v0.1.0 on, today's `latest` included
   # → 0:0 600 68           older images, under the production override
   ```

   On native Docker Engine on Linux, the owner depends on gossip-node's
   image. From `v0.1.0` on, today's `latest` included, the image runs as
   `10001:10001`, so the key must belong to `10001`, at mode `0600`. Older
   images run gossip-node as root, so the key stays owned `root:root`, uid
   and gid `0`, at mode `0600`. The production override drops all
   capabilities, so even root can't read a key it doesn't own: with the
   wrong owner, gossip-node exits at start and crash-loops. `stat` prints
   numeric IDs since the host may have no user `10001`.

   **Docker Desktop** reads and writes mounted host files as the user who
   runs Docker Desktop, not as root, so on macOS a directory or key owned by
   root gives `permission denied`, and gossip-node retries and never starts.
   There, give the directory and the key to that user, keeping mode `0600` on
   the key: `sudo chown -R "$(id -u):$(id -g)" /var/lib/sead/gossip-keys`.
4. Set `GOSSIP_IDENTITY_DIR=/var/lib/sead/gossip-keys` in `.env`, or delete
   any `GOSSIP_IDENTITY_DIR` line there so the default applies, then recreate
   gossip-node, or the relay, and check that its startup log shows the same
   PeerId as before:

   ```bash
   docker compose up -d gossip-node
   docker compose logs gossip-node | grep "peer ID"
   ```

   For the relay, use `docker compose -f compose.relay.yaml up -d` and
   `docker compose -f compose.relay.yaml logs gossip-node | grep "peer ID"`.

Keep the old copy until the PeerId checks out, then delete it, so no second
node starts with the same identity. Never give two running nodes one key: they
would share a PeerId.

### Container hardening

`compose.production.yaml` hardens every service:

- `cap_drop: [ALL]`, with no capability added back;
- `security_opt: [no-new-privileges:true]`;
- `read_only: true`, with a `tmpfs` on `/tmp`, and on `/run` for gossip-node
  and the gateway. edge-service gets no `/run` tmpfs, since Compose mounts its
  key files under `/run/secrets/`.

Each service writes only to its volume. SQLite's `-wal` and `-shm` files stay
next to their databases in each service's own volume, never on a `tmpfs`, so a
recreate keeps every committed write.

It also limits every service's resources:

- `mem_limit: 256m`, and `512m` on edge-service;
- `cpus: "0.5"`;
- `pids_limit: 256`.

The limits are sized for 1-vCPU, 2 GiB hosts. They are per-service ceilings,
not reservations: together they add up to 1.75 GiB of memory and 3 CPUs,
against measured peaks of at most 32 MiB and 12% of a core per service under a
sustained ingest, commit and pin burst. On larger hosts, raise them in
proportion.

Exceptions:

- **Every service runs as `sead`, uid and gid `10001`.** From `v0.1.0`, each
  image sets that user itself, so the overlay sets no `user:`. With all
  capabilities dropped, even root couldn't bypass file permissions, so each
  file a service reads or writes on native Docker Engine on Linux must belong
  to `10001`: each service's data volume and its databases, the key files, the gossip
  identity key ([Gossip identity key](#gossip-identity-key)) and the gateway's
  TLS key. A node set up with older images has them owned by uid `100` or by
  root: run the migration in
  [Moving a node to the v0.1.0 user](#moving-a-node-to-the-v010-user) when
  you switch to the `v0.1.0` images.
- **The gateway reads its TLS key, `server.key` at mode `0640`, from
  `./secrets`**, mounted read-only at `/etc/gateway/certs`, and writes no
  files. On native Docker Engine on Linux, `server.key` should be owned by
  `root`, group `10001`: the gateway runs as `10001` and reads the key through
  its group, so it can read the key but cannot rewrite it. A key owned by
  `10001` at `0600` also starts the gateway. A key that uid and gid `10001`
  can't read, such as one owned by `root` at `0600`, makes the gateway
  crash-loop with `server start: open /etc/gateway/certs/server.key:
  permission denied`.
- **edge-service gets a larger memory limit than the other services.** An
  out-of-memory kill between an XMSS signature and the event's post spends a
  key index without using it, so edge-service gets 512 MiB rather than
  256 MiB.

### Moving a node to the v0.1.0 user

From `v0.1.0`, every image runs as `sead`, uid and gid `10001`, which
`scripts/image-user.env` declares. Older images ran sead-core, edge-service,
source-data-service and pin-service as uid `100` and gid `101`, and gossip-node
and the gateway as root. Since every service drops all capabilities, the
`v0.1.0` images can't read or write files the old users own, and the old
images can't read or write files `10001` owns.

So change the owners **in the same step as the switch to the `v0.1.0`
images, never before**, with the stack stopped. `scripts/migrate-sead-ownership.sh`,
copied from the SEAD source repository at `v0.1.0` with only its comments and
log text reworded, does it: it
gives `10001:10001` to each file owned by uid `100` or `0`, leaves any other
owner alone and lists it as `[foreign]`, and logs the gossip identity key's
checksum before and after. A second run changes nothing.

On native Docker Engine on Linux, once per node:

1. While the stack still runs, update the clone to the version that pins the
   `v0.1.0` images, and pull them:

   ```bash
   git pull
   docker compose -f compose.yaml -f compose.production.yaml pull
   ```

2. Stop the stack, keeping its volumes:

   ```bash
   docker compose -f compose.yaml -f compose.production.yaml down
   ```

3. Set `GOSSIP_IDENTITY_DIR` to the directory gossip-node mounts, an
   absolute path: its value in `.env`, or, when `.env` doesn't set it, the
   default `/var/lib/sead/gossip-keys` in `compose.yaml`. When the node's key
   is still in `~/.sead/gossip-keys`, copy it there first, as
   [Gossip identity key](#gossip-identity-key) describes. Then find the
   `sead_data` volume's directory on the host; the volume's name comes from
   the project name `stardome-sead` that `compose.yaml` sets:

   ```bash
   GOSSIP_IDENTITY_DIR=<the directory gossip-node mounts>
   SEAD_DATA="$(docker volume inspect stardome-sead_sead_data -f '{{.Mountpoint}}')"
   ```

   This section targets a node still on the shared `sead_data` volume — the
   pre-v0.1.0 layout, which is also pre-split, so the databases are all there.
   If `docker volume inspect` fails because the node **already** moved to the
   per-service volumes (`edge_data`, `sead_core_data`, `pin_data`,
   `sourcedata_data`), do not pass an empty `SEAD_DATA`: point the script at
   each volume's mountpoint instead, e.g.

   ```bash
   SEAD_DATA=""   # already split — scan the per-service volumes below
   VOL_PATHS=""
   for v in edge_data sead_core_data pin_data sourcedata_data; do
     VOL_PATHS="$VOL_PATHS $(docker volume inspect "stardome-sead_${v}" -f '{{.Mountpoint}}')"
   done
   ```

   and use `$VOL_PATHS` in place of `"$SEAD_DATA"` in step 4. An empty path
   makes the script skip silently and exit 0, so a missing volume must be
   resolved here, never left blank.

4. Run the migration with `--dry-run` first, from the clone, and read each
   line: `[dry-run] would chown` names a file it would change, and
   `[foreign]` a file whose owner it doesn't know, which you check by hand:

   ```bash
   sudo IMAGE_USER_ENV=scripts/image-user.env \
     GOSSIP_IDENTITY_DIR="$GOSSIP_IDENTITY_DIR" \
     sh scripts/migrate-sead-ownership.sh --dry-run \
     "$SEAD_DATA" keys secrets "$GOSSIP_IDENTITY_DIR"
   ```

   Pass the four paths: given paths, the script scans only those, and
   skips its own defaults, which miss `keys/` and `secrets/`.
   `GOSSIP_IDENTITY_DIR` also tells it where the key to checksum is.

5. Run the same command without `--dry-run`. Check that the two
   `[key] checksum` lines match: changing an owner never changes the key.

   When the same update also moves the node off the shared `sead_data`
   volume, run the volume migration here, after the owners and before the
   start, in the same stop: create the volumes and run
   `scripts/migrate_volumes.sh`, as steps 7 and 9 of
   [docs/update-runbook.md](docs/update-runbook.md) describe. The order is
   owners, then volumes, then `up`: the ownership script changes owners in
   place on `sead_data`, where the data still is, and the volume migration
   copies those files and sets the same owner on every copy.
6. Start the stack, and check that gossip-node logs the PeerId it had before:

   ```bash
   docker compose -f compose.yaml -f compose.production.yaml up -d --wait
   docker compose -f compose.yaml -f compose.production.yaml logs gossip-node | grep "peer ID"
   ```

On **Docker Desktop**, the files in the clone and the gossip key directory
stay owned by you, since Docker Desktop shows them to the container as owned
by its user; only the `sead_data` volume, inside Docker Desktop's VM, needs
the migration. Run it in a container, with the stack stopped as in step 2,
`--dry-run` first:

```bash
docker run --rm -u 0 \
  -e IMAGE_USER_ENV=/src/image-user.env \
  -v "$PWD/scripts:/src:ro" \
  -v stardome-sead_sead_data:/mnt/sead_data \
  alpine:3.20 \
  sh /src/migrate-sead-ownership.sh --dry-run /mnt/sead_data
```

### Restarts and logs

`compose.yaml` gives every long-running service, from one `x-runtime` block:

- `restart: unless-stopped`, edge-service included, since its signers save
  their key index before each signature leaves them, so a restart never
  reuses a leaf (see
  [XMSS key state persistence](#xmss-key-state-persistence-org-and-edge-keys));
- the `local` log driver, keeping at most five 10 MB files per container;
- `stop_grace_period: 30s`, so `docker compose stop` sends each service
  `SIGTERM` and kills it only after 30 s.

Its health checks give sead-core, pin-service and source-data-service a 30 s
`start_period`, edge-service 60 s and the gateway 10 s, during which a failed
check doesn't count.

edge-service is in the `edge` profile, so `up -d` starts it only once the node
is enrolled and `COMPOSE_PROFILES=edge` is set in `.env`
([3d — Bring up edge-service](#3d--bring-up-edge-service)). **Every enrolled
node sets `COMPOSE_PROFILES=edge` in its `.env` before it deploys this
version.** Without it, a `docker compose down` leaves a running edge-service
orphaned, and a later `up -d` keeps its old image and environment.

### Image pins

`compose.production.yaml` and `compose.relay.yaml` pin each image as
`<image>:X.Y.Z@sha256:<digest>`: a release tag and the digest of the
multi-arch index ghcr.io serves for it. Docker pulls by the digest, so a node
runs that build until the pin is bumped here. The Compose config check in CI
fails on any image in either file without a tag and an `@sha256:` digest.
Which tags exist, and which ones a node may pin, are set in
[docs/image-tags.md](docs/image-tags.md#what-a-node-pins).

To bump an image to a new release `X.Y.Z`:

1. Read the digest of its index, and check the index lists `linux/amd64` and
   `linux/arm64`:

   ```bash
   docker buildx imagetools inspect ghcr.io/stardome-technology/stardome-sead/sead-core:X.Y.Z
   ```

   Take the `Digest:` line under `Name:`, not a per-platform digest under
   `Manifests:`.
2. On the image's `image:` line, replace both the tag before `@sha256:` and
   the digest after it. Bump gossip-node in both `compose.production.yaml` and
   `compose.relay.yaml`.
3. Check the result lists the new tag and digest:

   ```bash
   docker compose -f compose.yaml -f compose.production.yaml config --images
   docker compose -f compose.relay.yaml config --images
   ```

4. Open a PR. Once it merges, each node pulls the new build with `pull` and
   `up -d`, as in [Start](#start).

### Start

**On a fresh node, create the external `edge_data` volume once before the
first `up`.** It is declared `external: true` in `compose.yaml`, so Compose
never creates it, and `up` fails with "external volume not found" before any
container starts:

```bash
docker volume create stardome-sead_edge_data
```

The command is idempotent — re-running it on an already-deployed node is a
no-op. Why the volume is external (an empty `edge.db` would make the edge
sign from spent XMSS leaves, so a missing volume must stop the stack) is
covered in [Volumes](#volumes); updating an existing node instead of a fresh
install is [docs/update-runbook.md](docs/update-runbook.md).

**Give the new volumes to the image user before the first `up`.** A volume
created by `docker volume create` starts `root:root 0755`, and no service can
chown its own mount: edge-service fails with "attempt to write a readonly
database" (SQLite cannot create the WAL sidecars beside `edge.db`), and the
same for the other services' databases. Once per fresh node, with the stack
stopped:

```bash
for v in edge_data sead_core_data pin_data sourcedata_data; do
  docker run --rm -u 0 -v "stardome-sead_${v}:/mnt" alpine:3.22 \
    chown 10001:10001 /mnt
done
```

The same applies to every **bind-mounted host path** the stack writes to.
`GOSSIP_IDENTITY_DIR` is a host directory, prepared as the node playbook's
[`directories` section](https://github.com/Stardome-technology/stardome-sead-node-playbook/blob/v0.1.0/README.md#directories)
describes (gossip-node exits at start if it cannot write the identity key
there). For the offline tool images, give the image user any directory
mounted with `-v` that `--out-file` or `--key-index-db` writes into (see
[docs/bootstrap-genesis.md](docs/bootstrap-genesis.md), "Output directory
owner"). Key and secret *files* are covered by their own sections above; this
is about the *directories and volumes* that hold writable state.

Start the stack:

```bash
docker compose -f compose.yaml -f compose.production.yaml pull
docker compose -f compose.yaml -f compose.production.yaml up -d --wait

# Verify the gateway is up (TLS on by default; -k for self-signed)
curl -k https://localhost:30080/health
```

`--wait` returns once every service it started is healthy, or running for
gossip-node, which has no health check, and fails if one isn't within its
health check's retries. Then check the node's exposure:

```bash
# The only published ports are 30080 and 31002
docker compose -f compose.yaml -f compose.production.yaml ps --format '{{.Service}}: {{.Ports}}'

# /metrics without the token: 404, or 401 with GATEWAY_METRICS_TOKEN set
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:30080/metrics
```

From a machine outside the host's network, only `30080` and `31002` of the
stack's ports answer.

> **On a fresh node (or after `down -v`) `up -d` doesn't start `edge-service`
> — expected.** `edge-service` is in the `edge` profile, since it fails-fast
> until its `edge_authorization` is resolvable in sead-core, so it won't emit
> commits with empty `dependency_refs[94]`. Enrollment (POST org-genesis /
> edge-authorization) goes through the **gateway → sead-core** path and does
> not need edge-service, so the gateway does not wait on it. Follow
> [Step 3](#step-3--bootstrap-genesis) and edge-service is brought up at the
> end.
>
> **Until then, leave edge-service out of the gateway's health check.** The
> gateway's container health check fails while its `/health` reports
> `degraded`, which it does whenever a backend in `GATEWAY_HEALTH_BACKENDS` is
> down. With the default list, which includes edge-service, the gateway turns
> unhealthy on a fresh node, gossip-node, which waits for a healthy gateway,
> never starts, and `up -d --wait` fails. So before enrollment set
> `GATEWAY_HEALTH_BACKENDS=sead-core,storage,source-data` in `.env`, as
> `.env.example` shows; `/health` then reports `healthy` with 3 services.
>
> After the org is enrolled, set `COMPOSE_PROFILES=edge` in `.env` and remove
> the `GATEWAY_HEALTH_BACKENDS` line: `edge-service` then resolves its
> authorization from sead-core at startup, the gateway checks it again, and
> ordinary `up -d` / `down` cycles include it.

> **⚠️ About `-k` in the curl examples below.** The `-k` flag disables TLS
> certificate verification. It is used throughout this guide because the
> **isolated/own-party** deployment uses a **self-signed** cert, which curl
> would otherwise reject. For a **production/cross-org** deployment with a
> **public cert** (e.g. Let's Encrypt), **drop `-k`** so the standard PKI
> trust store verifies the gateway — or, for a private CA, replace `-k` with
> `--cacert <ca.crt>` to trust that specific CA. Using `-k` against a public
> cert silently disables the very verification the cert is meant to provide.
>
> The examples below use a `$CURL_TLS` variable so you can set it once per
> shell: `export CURL_TLS="-k"` (self-signed/isolated) or
> `export CURL_TLS=""` / `export CURL_TLS="--cacert /path/to/ca.crt"`
> (public/private CA). The health check above keeps `-k` inline for brevity.

> **⚠️ Gateway TLS — you must provide a certificate.** Place `server.crt` +
> `server.key` in `./secrets/`, or the gateway fails to serve HTTPS. The
> default `GATEWAY_TLS_CERT`/`GATEWAY_TLS_KEY` (`/etc/gateway/certs/...`) are
> **container** paths: `/etc/gateway/certs` is `./secrets` mounted inside the
> container — the host has no `/etc/gateway`. With certbot, the pair is a
> **copy** of two of its files: `fullchain.pem` → `server.crt`,
> `privkey.pem` → `server.key` (a renewal does **not** propagate by itself —
> a deploy hook must re-copy and restart the gateway). Choosing a public vs
> self-signed cert, the full certbot flow (issue, copy, hook, renew), and
> letting nginx terminate TLS instead: the
> [gateway README — TLS section](https://github.com/Stardome-technology/stardome-sead-gateway#tls-public-cert-production-vs-self-signed-isolatedown-party)
> is the single source.

### Configuration reference

| Variable | Service | Required | Default | Description |
|----------|---------|----------|---------|-------------|
| `COMPOSE_PROFILES` | — | No | — | Set to `edge` once the node is enrolled, so `up -d` and `down` include edge-service; see [Restarts and logs](#restarts-and-logs) |
| `LOG_LEVEL` | all | No | `info` | Logging verbosity |
| `EDGE_ORG_ID` | edge-service | **†** | — | Organization ID (hex) |
| `EDGE_ID` | edge-service | **†** | — | Edge device ID (hex) |
| `EDGE_SIGNING_KEY_FILE` | edge-service | **†** | — | Host path of the file holding the edge XMSS secret key (bare hex); see [Key files](#key-files) |
| `EDGE_TOKEN_SIGNING_KEY_FILE` | edge-service | **†** | — | Host path of the file holding the per-edge token XMSS secret key, which signs auth tokens (bare hex) |
| `EDGE_TOKEN_PUBLIC_KEY_FILE` | edge-service | **†** | — | Host path of the file holding the per-edge token XMSS public key (bare hex) |
| `EDGE_TOKEN_TTL` | edge-service | No | `300` | Auth token TTL in seconds |
| `EDGE_STORAGE_GATEWAY_URL` | edge-service | No | `storage-gateway:50052` | Storage gateway gRPC target |
| `EDGE_PIN_SERVICE_URL` | edge-service | No | `pin-service:50056` | Pin service gRPC target — replaces the storage-gateway IPFS pin leg; edge pins via the Go pin service (`sead_rpc.Storage`) |
| `EDGE_WATCHDOG_INTERVAL_SEC` | edge-service | No | `1` | DAG commit (watchdog) cadence in seconds — near-realtime commit publish |
| `EDGE_PIN_INTERVAL_SEC` | edge-service | No | `30` | IPFS pin loop cadence (independent, slow) |
| `EDGE_PIN_MAX_RETRIES` | edge-service | No | `20` | Max pin retries per receipt (`-1` = unlimited). Each attempt spends one XMSS leaf of the per-edge token key; with the default backoff, 20 span about 9.4 days |
| `EDGE_PIN_BACKOFF_BASE_SEC` | edge-service | No | `30` | Pin retry exponential backoff base (seconds) |
| `EDGE_PIN_BACKOFF_CAP_SEC` | edge-service | No | `86400` | Pin retry max backoff delay (seconds) |
| `EDGE_COMMIT_STRATEGY` | edge-service | No | `single` | `single` or `batch` |
| `EDGE_BATCH_FLUSH_INTERVAL_SEC` | edge-service | No | `300` | Batch flush interval |
| `EDGE_AUTHORIZATION_EVENT_ID` | edge-service | No | *(auto)* | Event_id (64 hex) of the `edge_authorization` that activated this edge, written into each `edge_commit`'s `dependency_refs` so commits resolve to their authorization graph on-chain. **Optional** — if unset, edge-service auto-resolves it from sead-core at startup; set it to override |
| `IPFS_API_BASE_URL` | storage-gateway | No | `https://ipfs.stardome.cloud` | IPFS API endpoint |
| `SOURCE_DATA_TRUSTED_VERIFIERS` | source-data-service | No | — | Comma-separated hex org_ids |
| `GOSSIP_ORG_ID` | gossip-node | **†** | — | Org ID (hex, 64 chars) — same as `EDGE_ORG_ID`; gossip-node's own org (always observed) |
| `GOSSIP_OBSERVE_ORGS` | gossip-node | No | — | Comma-separated 64-hex org_ids this node observes (own org always observed). Enables cross-node sync |
| `GOSSIP_BOOTSTRAP` | gossip-node | No | — | Comma-separated libp2p multiaddrs of other nodes to dial at startup (`/ip4/<ip>/tcp/31002/p2p/<peerid>`). A **transport entry point** to join the mesh — not org-specific; any reachable peer works. mDNS/DHT also discover peers |
| `GOSSIP_ADVERTISE` | gossip-node, relay | **†** | — | Multiaddr this node advertises to peers (`/ip4/<public_ip>/tcp/31002`). Without it the node advertises its container IP and every peer dial fails ("no good addresses" / "dial to self") |
| `GOSSIP_IDENTITY_DIR` | gossip-node, relay | No | `/var/lib/sead/gossip-keys` | Host directory bind-mounted at `/data/gossip-keys`, which holds the persistent libp2p identity key. Keep it an absolute path, so every user who runs `docker compose` mounts the same key ([Gossip identity key](#gossip-identity-key)) |
| `GOSSIP_IDENTITY_KEY_FILE` | gossip-node, relay | No | `/data/gossip-keys/gossip-identity.key` | Persistent libp2p identity key path inside the container. Must be **inside** `/data/gossip-keys`, the directory mounted from `GOSSIP_IDENTITY_DIR` — a path outside it is not persisted, so the PeerId is regenerated on every recreate and published bootstrap multiaddrs go stale ("peer id mismatch") |
| `GOSSIP_LISTEN` | gossip-node | No | `/ip4/0.0.0.0/tcp/31002` | gossip-node libp2p listen multiaddr |
| `GOSSIP_HEARTBEAT_SEC` | gossip-node | No | `10` | Frontier publish interval (seconds) |
| `GOSSIP_CORE` | gossip-node | No | `sead-core:50051` | Local sead-core gRPC target |
| `GOSSIP_GATEWAY` | gossip-node | No | `gateway:50054` | Local gateway Sync gRPC target |
| `GOSSIP_MDNS` | gossip-node | — | `false` in production, `true` in development | Enable mDNS LAN peer discovery. Set in each overlay, not read from `.env` |
| `GOSSIP_DHT` | gossip-node | — | `true` in both overlays | Enable Kademlia DHT peer discovery. Set in each overlay, not read from `.env` |
| `GOSSIP_PNET` | gossip-node | No | `false` | Enable private-network enforcement |
| `SEAD_AUTH_SECRET` | gateway | **†** | — | Shared secret the gateway requires as `Authorization: Bearer <value>` on its public HTTPS endpoints. It guards the gateway's **public** API (the gRPC calls between the internal C++ services and `gossip-node` do **not** use it). The gateway itself treats an empty value as "auth disabled" (any request accepted with no token), but these Compose files reject an empty value, so a node never starts with auth off by mistake; any **non-empty** value becomes a hard, single accepted Bearer (not "any string"). Generate it with e.g. `openssl rand -hex 32` |
| `GATEWAY_TLS_ENABLED` | gateway | No | `true` | Enable TLS termination (set false to disable) |
| `GATEWAY_TLS_CERT` / `GATEWAY_TLS_KEY` | gateway | No | `/etc/gateway/certs/server.crt` / `.key` | TLS cert/key paths **inside the container** — `/etc/gateway/certs` is `./secrets` mounted; the host has no `/etc/gateway`. Public vs self-signed, certbot issuance/renewal: [gateway README, TLS](https://github.com/Stardome-technology/stardome-sead-gateway#tls-public-cert-production-vs-self-signed-isolatedown-party) |
| `GATEWAY_AUTH_CBOR_ENABLED` | gateway | No | `true` | CBOR auth-token verification (collapsed from auth-service) |
| `GATEWAY_METRICS_ENABLED` | gateway | No | `true` | Enable `/metrics` endpoint; `false` removes the route |
| `GATEWAY_METRICS_TOKEN` / `GATEWAY_METRICS_TOKEN_FILE` | gateway | No | — | Bearer token `/metrics` requires. With gateway auth on and no token, the gateway doesn't serve `/metrics`; see [docs/setup-vps.md, "`/metrics`"](docs/setup-vps.md#25-metrics) |
| `GATEWAY_PEER_TLS_INSECURE` | gateway | — | `false` in production, `true` in development | Skip TLS verification of peer gateways. Set in each overlay, not read from `.env` |
| `GATEWAY_PEER_CA_CERT` | gateway | No | — | PEM CA bundle to verify peer gateways on a private CA |
| `GATEWAY_HEALTH_BACKENDS` | gateway | No | `sead-core,edge-service,storage,source-data` | Backends the gateway `/health` probes |
| `SVC_SEAD_CORE_GRPC` | gateway | No | `sead-core:50051` | sead-core gRPC target |
| `SVC_EDGE_SERVICE_GRPC` | gateway | No | `edge-service:50055` | edge-service gRPC target |
| `SVC_STORAGE_GRPC` | gateway | No | `storage-gateway:50052` | storage-gateway gRPC target |
| `SVC_SOURCE_DATA_GRPC` | gateway | No | `source-data-service:50053` | source-data-service gRPC target |
| `GATEWAY_GRPC_PORT` | gateway | No | `50054` | Gateway Sync gRPC port |

**†** Required: the Compose files read it as `${VAR:?}`, so with it unset or
empty `docker compose` exits non-zero naming it. `.env.example` holds example
values for these only so that `docker compose config` resolves; replace them.

> **Gateway config:** the full gateway configuration (TLS, auth, timeouts,
> gRPC targets) is documented in the
> [stardome-sead-gateway](https://github.com/Stardome-technology/stardome-sead-gateway)
> README. The gateway is the single public surface; the C++ services are
> gRPC-only and publish no public HTTP ports.

---

## Step 3 — Bootstrap genesis

> This section is for a **fresh/blank node** (or a **renewal** when a bounded
> `not_after` closes — same procedure, done before the new window is needed).
> Follow it top to bottom. The stack is already up from [Step 2 / Start](#start).

Before the DAG accepts events, register your organization and authorize
your edge. The easiest way is using the `gen-bootstrap` tool, which
builds and signs the CBOR envelopes for you.

> **⚠️ Pass `--key-index-db` on every `gen-bootstrap` signing command for one
> org key.** XMSS is one-time: `org-genesis`, `edge-authorization` and
> `token-signing-key-authorization` are separate signatures under the same org
> key and **must** use distinct leaf indices.
> Point every signing command (`org-genesis`, `edge-authorization`,
> `token-signing-key-authorization`, `org-key-revoke`) at the **same**
> `--key-index-db /data/org-key-index.db`
> file (inside a mounted directory) and run them **serialized** — the store
> advances the leaf index across runs (0, 1, …). Running the commands without
> a shared store signs both at leaf 0 and **permanently compromises the org
> key** (WOTS+ leaf reuse). From `sead_v1.4.0` the edge holds **no** org key:
> keep this DB on the offline machine that signs and **do not copy it to the
> edge** — it persists the org key's full secret key, and a writable copy
> forks the signer state. Pre-1.4.0 installs only: see
> [docs/bootstrap-genesis.md — Seed the org key index](docs/bootstrap-genesis.md#seed-the-org-key-index-into-edge-service-bootstrap--seed--first-start).

### 3a — Generate the module endorsement signature

The OrgGenesis event requires a **module endorsement signature**: an XMSS
signature produced by the Stardome hardware module (SGE/SSP) over the
CBOR array `[org_id, org_pk, not_before, not_after]`. This proves the
module's XMSS key is installed in a genuine Stardome device.

> **Multiple modules and the org lifecycle.** OrgGenesis accepts **one or
> more** endorsements (k ≥ 1). The enrolled-module set is bound to the *org*
> (any enrolled module may attest for any of the org's edges), it only ever
> **grows** (add modules later via `org_key_revoke` → re-genesis; removal
> requires a new org key), and it is enforced only on the challenge path
> (`/verify`), never at ingest. Since `sead_v1.4.3` the
> `org_key_revoke` → re-genesis ceremony is costly: the revoke cascades to
> every edge key and token key of the org, permanently, so after it each edge
> needs a new edge key, a new edge id (`edge_id = SHAKE256(edge_pk)`), a fresh
> `edge_authorization`, and a fresh event-12 `token_signing_key_authorization`.
> A dedicated module-extension event is designed to remove the ceremony and
> this cost; it is **not implemented and has no announced release** — plan
> around the ceremony as it stands today. "Organization" here is a functional unit —
> the smallest logical unit that can exist on the SEAD and spin edges — not
> necessarily a company. See [docs/module-endorsement.md](docs/module-endorsement.md).

The module's XMSS private key lives inside the hardware — it cannot be
exported. You must connect the module via UART and use
`stardome-client endorse` to request the signature.

> **Module not on the bench?** If the module is already mounted and connected
> to its host, and only reachable over your network, your host firmware can
> produce the same endorsement by relaying the `FLAG_SIGN` exchange. The
> on-wire contract your firmware must implement — what to build, call, and
> parse back — is [docs/remote-endorsement.md](docs/remote-endorsement.md).

#### Generate the signature

```bash
# Request the module to sign the org-endorsement payload.
# The 4 values (org_id, org_pk, not_before, not_after) are placed as
# source-data leaves in the module's Merkle tree. The module signs
# the tree root and returns the attestation.
# If using the provided stardome-client on a local Stardome module:
./bin/stardome-client --port /dev/ttyUSB0 endorse \
  --org-id <org_id_hex> \
  --org-pk <org_pk_hex> \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec> \
  --out-tree endorse_tree.bin \
  --out-attestation endorse_att.bin
  --quiet
```

The command prints the required hex values to stdout. You do **not** need
to manually parse the binary files — the tool already shows:

```
Module XMSS public key:
  <module_pk_hex>

Merkle root (32 bytes):
  <merkle_root_hex>

XMSS signature (<N> bytes):
  <sig_hex>

Use with gen-bootstrap:
  --module-merkle-root <merkle_root_hex>
  --module-signature <sig_hex>
```

Copy these values for the next step. The `endorse` command reuses the
standard `FLAG_SIGN` wire path — no firmware changes needed.

> **Important — timestamps are UNIX epoch seconds.**
> `not_before` and `not_after` are **UNIX epoch seconds** (UTC), e.g.
> `1770336000` for 2026-03-01T00:00:00Z. The server compares them
> numerically and rejects `not_before > not_after`. This is **not**
> an opaque byte comparison — the values encode a real validity window.
>
> Get the current UNIX timestamp:
> ```bash
> date +%s
> ```
>
> **What `not_after` really means (read this).** `not_before`/`not_after` are the
> **overall validity window** of the org key (org-genesis) or edge authorization
> (edge-authorization). They are **NOT** a window within which you must perform a
> single one-off action. While `now` is inside `[not_before, not_after]` the key is
> authorized; **after `not_after` passes, verifiers reject new events from it** (e.g.
> sead-core returns `ERR_EDGE_NOT_AUTHORIZED: no active edge authorization`), and a
> previously-working edge stops committing. Set `not_after = 0` for **no expiry**, or
> pick a comfortably long window (years) for long-lived deployments. A bounded
> `not_after` means the org/edge must be **re-enrolled** (regenerate + re-post
> org-genesis / edge-authorization) once the window closes.
> Convert a date to UNIX seconds:
> ```bash
> date -d "2026-03-01 00:00:00 UTC" +%s
> ```
>
> `--not-before` defaults to `$(date +%s)` if omitted.
> `--not-after` defaults to `0` (no expiry) if omitted.
>
> **Critical:** The `org-genesis` command below **must** receive the
> EXACT SAME `--not-before` and `--not-after` integer values, because the
> Merkle tree leaf committed to those raw bytes. Passing no values uses
> defaults that must match within the same second — **always pass them
> explicitly to avoid clock-skew mismatch.**

### 3b — Register the organization (OrgGenesis)

Confirm the stack is up and note the baseline health — on a fresh node
`edge-service` is **not** yet running (expected):

```bash
curl -k https://localhost:30080/health
# Expected on a fresh node, with GATEWAY_HEALTH_BACKENDS set as in Start:
# status=healthy, total_services=3 (edge-service starts only after 3c
# enrolls the edge, and the health check leaves it out until 3d).
```

The `gen-bootstrap` tool can read the attestation file directly from step 3a.
It is available as a Docker image — no source build needed:

```bash
# Pull the gen-bootstrap image (public, no auth needed)
docker pull ghcr.io/stardome-technology/stardome-sead/gen-bootstrap:latest

# Register the org — feed the attestation binary directly.
# Mount the directory containing the attestation file and cd to the
# same relative location so the container sees the correct path.
# For example, if the attestation file is at ../signatures/endorse_att.bin:
cd ../signatures
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --attestation-file /data/endorse_att.bin \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db
```

> **Important:** Docker only sees files inside mounted volumes. The
> `--attestation-file` path must be inside a directory you passed with
> `-v`. If the file is elsewhere, mount that directory instead:
> `docker run --rm -v /absolute/path/to/signatures:/data ...`

> **Output directory owner:** from `0.1.0`, the tool images run as uid
> `10001`. On native Docker Engine on Linux, the directory you mount with
> `-v` must be writable by `10001` whenever the tool writes there, as with
> `--out-file` or `--key-index-db`, or the tool can't write its output. Give
> the directory to that user, `sudo chown 10001:10001 <dir>`, or run the tool
> as yourself with `docker run --user "$(id -u):$(id -g)" ...`. An
> `org-key-index.db` an older image wrote is owned by root: give it to the
> user that runs the tool before the next signing command. Docker Desktop
> needs neither.

The `--attestation-file` option extracts the module's public key, Merkle root,
and XMSS signature from the attestation CBOR binary, and derives the
`module_id` as `SHAKE256(module_pk)` automatically.

> **Multiple modules in one genesis:** `--attestation-file` is **repeatable** —
> pass one file per module (each produced by `stardome-client endorse` with
> the **same** `--org-id/--org-pk/--not-before/--not-after`) and the genesis
> enrolls all of them. Duplicate modules are rejected before signing. Example:
> add `--attestation-file /data/endorse_att_m2.bin` to the command above.
> See [docs/module-endorsement.md](docs/module-endorsement.md#tooling-note).

Alternatively, you can pass individual module arguments (legacy):

```bash
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --module-id <module_id_hex> \
  --module-pk <module_pk_hex> \
  --module-merkle-root <merkle_root_hex> \
  --module-signature <sig_hex> \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db
```

The `--not-before` and `--not-after` values **must** match exactly what
you passed to `stardome-client endorse` in step 3a. If omitted, the tool
defaults to the current time (`not_before`) and `0` (`not_after`), which
will cause a signature mismatch if the endorsement was generated with
different values.

This outputs a hex string. Use `--out-file` to write it to a file, then POST it:

```bash
# Write the envelope to a file (avoids terminal copy-paste issues)
docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap org-genesis \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --attestation-file /data/endorse_att.bin \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/envelope.hex

# POST the file contents as the JSON value
# (the gateway requires a Bearer token — set SEAD_AUTH_SECRET in .env)
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://localhost:30080/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat envelope.hex)\"}"
```

> **Tip:** The envelope hex can be very large (XMSS signatures are ~18 KB).
> Using `--out-file` avoids terminal scroll and copy-paste truncation.

> **Capture the org-genesis event_id (needed in 3c).** The POST response
> returns the org_genesis `event_id` (a 64-hex string). Save it — the
> `edge-authorization` command in step 3c must pass it as
> `--genesis-event-id`. Example:
> ```bash
> # response: {"event_id":"<64-hex>","event_type":1,"event_type_name":"org_genesis","status":"accepted"}
> GENESIS_EVENT_ID=<64-hex>
> ```

**What's inside the envelope** — the CBOR body is equivalent to this JSON:

```json
{
  "org_id": <hex bytes>,
  "org_pk": <hex bytes>,
  "not_before": <unix timestamp>,
  "not_after": <0 or timestamp>,
  "module_endorsements": [
    [<module_id_hex>, <module_pk_hex>, <merkle_root_hex>, <sig_hex>]
  ]
}
```

| CBOR key | Field | Type | Description |
|----------|-------|------|-------------|
| `1` | `org_id` | bytes | Organization identifier (SHAKE256 of public key) |
| `2` | `org_pk` | bytes | Organization's XMSS public key |
| `3` | `not_before` | unsigned int | Validity start (UNIX epoch seconds) |
| `4` | `not_after` | unsigned int | Validity end (`0` = no expiry) |
| `5` | `module_endorsements` | array | Array of `[module_id, module_pk, merkle_root, signature]` |

The envelope is signed by the **org key** (the same keypair being
registered). This bootstraps the org's identity in the DAG.

### 3c — Authorize the edge (EdgeAuthorization)

```bash
# The 64-hex org_genesis event_id captured in step 3b:
GENESIS_EVENT_ID=<org_genesis_event_id_64hex>

docker run --rm -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap edge-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --genesis-event-id "$GENESIS_EVENT_ID" \
  --edge-id <edge_id_hex> \
  --edge-pk <edge_pk_hex> \
  --not-before <unix_epoch_sec> \
  --not-after <unix_epoch_sec> \
  --key-index-db /data/org-key-index.db \
  --out-file /data/envelope.hex
```

> `--genesis-event-id` is **required**: it is written into the
> edge-authorization's `dependency_refs` (field 94), pointing at the
> `org_genesis` from step 3b. sead-core resolves the authorization against
> that specific genesis (content-addressed authority resolution) and rejects
> an `edge_authorization` with no such reference (`ERR_MISSING_DEPENDENCY`).
> If the referenced genesis isn't present yet, sead-core holds the
> authorization pending and promotes it once the genesis lands.

The `--not-before` and `--not-after` default to `now` and `0` respectively
if omitted. The `not_before`/`not_after` here are the edge's authorization
window — independent of the org genesis values.

POST the output hex to sead-core (via the gateway):

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://localhost:30080/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat envelope.hex)\"}"
```

**What's inside** — equivalent JSON:

```json
{
  "org_id": <hex bytes>,
  "edge_id": <hex bytes>,
  "edge_pk": <hex bytes>,
  "not_before": <unix timestamp>,
  "not_after": <0 or timestamp>
}
```

| CBOR key | Field | Type | Description |
|----------|-------|------|-------------|
| `1` | `org_id` | bytes | Organization identifier |
| `2` | `edge_id` | bytes | Edge device identifier |
| `3` | `edge_pk` | bytes | Edge device's XMSS public key |
| `4` | `not_before` | unsigned int | Authorization start (UNIX epoch seconds) |
| `5` | `not_after` | unsigned int | Authorization end (`0` = no expiry) |

The envelope is signed by the **org key** (the same one registered in
step 3b). This proves the org authorizes this edge.

### 3c-bis — Authorize the token key (TokenSigningKeyAuthorization)

Since the token-key cutover (`sead_v1.4.0`) the edge signs every pin/auth
token with its **per-edge token key** (generated in [Step 1](#step-1--generate-keys),
mounted at `EDGE_TOKEN_SIGNING_KEY_FILE`). That key must be **authorized by
the org root** before edge-service can mint accepted tokens — without it,
pinning fails with invalid-token errors even though enrollment looks green.
Sign it on the offline laptop with the **same `--key-index-db`**, after the
3c signing run has exited (one signer, one index, sequential runs):

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd):/data" \
  ghcr.io/stardome-technology/stardome-sead/gen-bootstrap token-signing-key-authorization \
  --org-id <org_id_hex> \
  --org-signing-key <org_secret_key_hex> \
  --org-public-key <org_public_key_hex> \
  --edge-id <edge_id_hex> \
  --token-public-key <token_public_key_hex> \
  --edge-authorization-event-id <edge_authorization_event_id_64hex> \
  --not-before "$(date +%s)" \
  --not-after 0 \
  --key-index-db /data/org-key-index.db \
  --out-file /data/token-key-authorization.hex
```

> `--edge-authorization-event-id` is the event_id of the envelope signed in
> 3c (capture it from the POST response or recompute from `envelope.hex`);
> it is written into `dependency_refs` (field 94) so the token authorization
> is anchored to this edge's authorization. `--not-before`/`--not-after` have
> **no defaults** here — pass them explicitly (`0` = no expiry).

POST it like the previous envelopes:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://localhost:30080/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat token-key-authorization.hex)\"}"
```

Verify it landed:

```bash
curl $CURL_TLS https://localhost:30080/events/<token_key_authorization_event_id_64hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: HTTP 200, the stored event
```

**Pinning through someone else's node?** If your edge's pins land on a SEAD
node you do not operate — e.g. you pin through a partner's IPFS node — the
event 12 above must be posted **on that node too**, with the same `GET
/events/<event_id>` check there. Each node resolves token keys from its own
index: an event 12 accepted only on your local node leaves the pinning node
without an active token key, and its gateway rejects every pin with
`403 no_active_token_key` even though your own node is fine. Post the same
envelope there:

```bash
# CURL_REMOTE: the pinning node's base URL, e.g. https://ipfs.example.net:30080
curl $CURL_TLS -X POST $CURL_REMOTE/events \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d "{\"envelope_hex\": \"$(cat token-key-authorization.hex)\"}"

curl $CURL_TLS $CURL_REMOTE/events/<token_key_authorization_event_id_64hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: HTTP 200, the stored event — on THAT node
```

The same applies to `edge_authorization` (event 3): the pinning node must
have it as well. The same procedure, per edge, is step 3 of
[docs/replace-lost-node-runbook.md](docs/replace-lost-node-runbook.md); the
cutover ordering rules are in
[docs/token-key-cutover.md](docs/token-key-cutover.md).

### Envelope structure (all three events)

Every event is wrapped in a `SeadEnvelope`. The `gen-bootstrap` tool
builds this for you, but here is what it contains:

```json
{
  "protocol_version": "1.1.2",
  "event_type": <1, 10 or 12>,
  "event_id": <32 bytes hex>,
  "body": <canonical CBOR bytes hex>,
  "signature": <XMSS signature bytes hex>
}
```

| CBOR key | Field | Type | Description |
|----------|-------|------|-------------|
| `1` | `protocol_version` | text string | Always `"1.1.2"` |
| `2` | `event_type` | unsigned int | `1` = OrgGenesis, `10` = EdgeAuthorization, `12` = TokenSigningKeyAuthorization |
| `3` | `event_id` | bytes (32) | SHAKE256 hash of canonical CBOR of the body |
| `4` | `body` | bytes | Canonical CBOR of the inner event body |
| `5` | `signature` | bytes | XMSS signature over `{event_type, event_id}` |

### Verify

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS https://localhost:30080/orgs/<org_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: {"status":"active","org_pk_hex":"<pk>"}

curl $CURL_TLS https://localhost:30080/edges/<org_id_hex>/<edge_id_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
# Expected: {"status":"authorized","edge_pk_hex":"<pk>"}
```

### 3d — Bring up edge-service

The org and edge are now enrolled and the token key is authorized (3c-bis).
**Do not copy `org-key-index.db` to the
edge.** From `sead_v1.4.0` edge-service has no org signer: it signs with the
edge key and the token key only, never opens an org-key row, and creates its
own `edge.db` on first start. The index DB persists the org key's **full
secret key**, and the offline machine keeps signing with it (token-key
authorizations, revocations, rotations) — a copy on the edge would put the
org's secret on an internet-facing node and fork the signer state, a WOTS+
leaf reuse waiting to happen. Pre-1.4.0 releases did resume the org signer
from that seed; that procedure is in
[docs/bootstrap-genesis.md — Seed the org key index](docs/bootstrap-genesis.md#seed-the-org-key-index-into-edge-service-bootstrap--seed--first-start),
marked pre-cutover only.

Enable the `edge` profile in `.env`, so every later `up -d` and `down`
includes `edge-service`, remove the `GATEWAY_HEALTH_BACKENDS` line set for
the fresh node ([Start](#start)), so the gateway's health check includes
edge-service again, then start it (it auto-resolves the
`edge_authorization` event_id from sead-core at startup) and confirm the whole
stack is healthy:

```bash
sed -i.bak '/^GATEWAY_HEALTH_BACKENDS=/d' .env
echo 'COMPOSE_PROFILES=edge' >> .env
docker compose -f compose.yaml -f compose.production.yaml up -d --wait

# Expect 4/4 healthy (edge-service now ok)
curl -k https://localhost:30080/health
```

Enrollment is complete. From here ordinary `up -d` / `down` cycles work
normally.

### Key rotation and revocation

To retire a compromised or rotated org key, post an `org_key_revoke` event
(event_type 2). The envelope is **generated** with the `gen-bootstrap` tool
(`org-key-revoke` subcommand, signed with the current active org key on a
secure offline laptop) and then **POSTed** to `/events` — full procedure,
flags table, and the two rotation orderings (new `org_id`: genesis-then-revoke;
same `org_id`: revoke-then-genesis) are in
[docs/bootstrap-genesis.md — Key revocation](docs/bootstrap-genesis.md#key-revocation).

> **Valid since `sead_v1.4.3`:** `org_key_revoke` **cascades** to the org's
> edge keys and token keys — their tokens stop too, permanently (a revoked
> identity can never be re-authorized). Note the known limitation: a new
> `org_genesis` signed by the stolen (revoked) key still reactivates the org,
> so revocation alone does not lock out an attacker who holds the key —
> physical and key-custody controls still apply. A dedicated module-extension
> event is designed to remove this limitation; it is not implemented and has
> no announced release.

### Token-key cutover (sead_v1.4.0)

What a new deployment needs to know: the edge holds **no org key**. edge-service
signs per-pin auth tokens with a **per-edge token key**
(`EDGE_TOKEN_SIGNING_KEY_FILE` + public), generated for that edge and authorized
offline by the org root, which never leaves the laptop. Deploy edge-service
1.4.2 or later: 1.4.0 and 1.4.1 are deprecated. There is **no edge-side
dual-key window** — the org-key flags were removed with the org signer.

The full history, the cutover order, the 1.4.0/1.4.1 start refusal,
and the high-water-mark migration at the first 1.4.2 start are in
[docs/token-key-cutover.md](docs/token-key-cutover.md).

---

## Step 4 — IPFS pinning

In the Go Gateway architecture, the **gateway** is the single public surface
for IPFS pinning. The `auth-service` and `verifier-service` are collapsed into
the gateway, and the C++ services are gRPC-only (no public HTTP ports).

### Pin an artifact

The gateway exposes `POST /pin` (native Go handler). It requires a valid CBOR
auth token for the target org, passed in the request body:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS -X POST https://localhost:30080/pin \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET" \
  -d '{
    "artifact": "<artifact_hex>",
    "auth_token": "<base64url-encoded CBOR auth token>"
  }'

# Response:
# {
#   "cid": "<ipfs-cid>",
#   "payload_hash": "<hex>",
#   "status": "pinned"
# }
```

> **`payload_hash` is SHAKE256-256** (64 hex chars) of the raw artifact bytes —
> the same digest as the DAG `payload_hash` (`edge_commit` body key 3) and the
> auth-token `payload_hash` field (key 8). It is echoed from the pin service,
> which keys its CID tracker by exactly this value, so it is always resolvable
> via `GET /cid/{payload_hash}`. Do **not** substitute a SHA-256 of the
> artifact: hardware-attestation internals are SHA-256, but the DAG/pin key is
> SHAKE256 (see `docs/13-sead-identity-and-hash-map.md` §5).

Retrieve a pinned artifact by its payload hash:

```bash
# CURL_TLS: "-k" for self-signed/isolated, "" or "--cacert <ca.crt>" for public/private CA
curl $CURL_TLS https://localhost:30080/cid/<payload_hash_hex> \
  -H "Authorization: Bearer $SEAD_AUTH_SECRET"
```

> **Token minting:** the edge-service auto-generates per-pin auth tokens
> internally (signed by the per-edge token key) when it commits an artifact and
> pins it to IPFS via the Go pin service (`sead_rpc.Storage`) over gRPC.
> The standalone `POST /auth/token` HTTP endpoint on edge-service is
> **removed** in the Go Gateway migration — edge-service is gRPC-only.
> For the IPFS auth stack deployment (minimal sead-core + gateway), see
> [stardome-ipfs](https://github.com/Stardome-technology/stardome-ipfs).

### Token structure

See [sead_auth_token_v1.0.0.cddl](https://github.com/Stardome-technology/stardome-cbor-schemes/blob/main/sead_auth_token_v1.0.0.cddl)

| CBOR key | Field | Type | Description |
|----------|-------|------|-------------|
| `1` | `org_id` | bytes | Organization identifier |
| `2` | `scope` | text string | `"ipfs_pin"` |
| `3` | `expiry` | unsigned int | UNIX timestamp (`0` = no expiry) |
| `4` | `nonce` | bytes (16) | Random challenge |
| `5` | `signature` | bytes | XMSS signature over fields 1-4 |
| `8` | `payload_hash` | bytes (32) | (optional) Binds token to a specific artifact |

Token is **base64url-encoded** CBOR (`RFC 4648 §5`, no padding).

> **Note:** The standalone `gen-token` CLI tool exists for build-time
> testing but is **not recommended** for production use, because each
> invocation loads the key from hex and always starts at index 0.
> Prefer the edge-service's internal per-pin token generation to ensure
> the XMSS one-time index advances correctly.

---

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

---

## Git workflow

This repository follows GitHub Flow (https://docs.github.com/en/get-started/using-github/github-flow).
The authoritative rules for contributors and agents are in the `## Git workflow`
section of [AGENTS.md](AGENTS.md).
