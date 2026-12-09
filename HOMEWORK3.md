# Homework 3: Isolated `abox` (`kagent-1.0`), Multi-Tenant `x-ray`, and `alwayson` Memory Lifecycle

This document records the local deployment and end-to-end verification of **Fwdays Always-on Agents Homework 3** in this `abox` (`kagent-1.0`) worktree on macOS ARM64 (Apple Silicon), with strict host isolation and zero remote GitHub changes.

## Architecture & Host Isolation

```mermaid
flowchart LR
  subgraph Host["macOS Host (.local/ isolated, zero sudo)"]
    AO["alwayson (127.0.0.1:8092)\n--mcp-server=xray=http://xray.localtest.me:18080/mcp/t/alwayson\n--mcp-header=xray:Authorization=Bearer xat_...<REDACTED>"]
    PF["kubectl port-forward\n127.0.0.1:18080 -> svc/agentgateway-external:80"]
    AO --> PF
  end

  subgraph Cluster["KinD cluster: abox (K8s v1.37.0, .local/kubeconfig-abox)"]
    GW["agentgateway-external\nGateway + HTTPRoute\nHost: xray.localtest.me"]
    subgraph XRayPod["deploy/xray (namespace: xray, 2/2 Running)"]
      XR["xray v2.12.0\nserve-snapshots -store=cells -require-token\n/mcp/admin | /mcp/t/alwayson | /mcp/t/team-b"]
      EMB["embedder (native sidecar)\nnomic-embed (256-dim MRL)"]
      XR <--> EMB
    end
    ETCD[("Kubernetes API / etcd\nMemoryCell CRDs (xray.triageagent.dev/v1)\n- x-ray-tenant / x-ray-agent (SHA-256 hash)\n- note (JSON + 256-dim float32 vec)\n- mental_map (trial-triage-services)")]
    PF --> GW --> XR --> ETCD
  end
```

### Strict Host Isolation Measures

- **Isolated tooling (`.local/bin/`, zero `sudo`):**
  - `tofu` `v1.13.11` (`darwin_arm64` standalone archive from `opentofu/opentofu`).
  - `kind` `v0.33.0` (`darwin-arm64`, required for Kubernetes `v1.37.0` nodes).
  - `kubectl-ate` `v1.0.1` (`darwin-arm64` from `kagent-dev/substrate`, SHA-256 verified).
- **Isolated kubeconfig:** [`bootstrap/cluster.tf`](bootstrap/cluster.tf) explicitly sets `kubeconfig_path = abspath("${path.module}/../.local/kubeconfig-abox")`.
  - Before `tofu apply`: `~/.kube/config` SHA-256 `b9230826190f37c03718756a9251a39cb156690a046737eed1c5dbe9b9d1920a`, context `kafka-sre`.
  - After `tofu apply`: `~/.kube/config` SHA-256 `b9230826190f37c03718756a9251a39cb156690a046737eed1c5dbe9b9d1920a`, context `kafka-sre` (byte-for-byte untouched).
  - Existing clusters (`kafka-sre-*`, `fwdays-hw2`) and `~/.bashrc` were never modified (`scripts/setup.sh` was intentionally not run verbatim).
- **Secret hygiene:** `.local/` and `.env` are ignored in [`.gitignore`](.gitignore). Tokens are stored only in `0600` files under `.local/secrets/` and redacted everywhere as `xat_...<REDACTED>`.

---

## Task 1 — Provision `abox` (`kagent-1.0`) & Reach `x-ray` via `agentgateway`

### Provisioning Commands

```bash
export PATH="$PWD/.local/bin:$PATH"
export KUBECONFIG="$PWD/.local/kubeconfig-abox"

# 1. Provision KinD (K8s v1.37.0) + Flux Operator + ResourceSet (releases-kagent-1.0)
(cd bootstrap && tofu init && tofu apply -auto-approve)

# 2. Seed Substrate CA/JWT pools, DB passwords, and alwayson Secrets (no raw secrets echoed)
set -a && source /Users/roman/devops/fwdays-alwayson/.env && set +a
export GITHUB_PERSONAL_ACCESS_TOKEN="$(gh auth token)"
bash scripts/seed.sh

# 3. Expose agentgateway locally without sudo or cloud-provider-kind
kubectl -n agentgateway-system port-forward svc/agentgateway-external 18080:80
```

### Verified Cluster & Flux Reconciliation State

All core `releases-kagent-1.0` (`1.0.1`) components reconciled cleanly:

| Namespace | HelmRelease / Workload | Version | Ready | Notes |
|---|---|---|---|---|
| `agentgateway-system` | `agentgateway` + `agentgateway-crds` | `1.8.1` | `True` | `Gateway/agentgateway-external` `Programmed=True`; `HTTPRoute/xray` binds `["xray.localtest.me"]` |
| `xray` | `xray` (`deploy/xray`) | `2.12.0` | `True` (`2/2`) | Main container `xray:v2.12.0` (`-store=cells -require-token`) + native sidecar `embedder` (`nomic-embed:v1.18.1-4ccc0ff`, 256-dim); CRD `memorycells.xray.triageagent.dev/v1` installed |
| `podcertificate-controller-system` | `substrate-podcert` | `1.0.1` | `True` (`1/1`) | Signs pod identity and service DNS certificates |
| `ate-system` | `substrate` + `substrate-atelet` + `substrate-crds` | `1.0.1` | `True` | `ate-api-server` (2/2), `ate-controller` (1/1), `ate-idp-server` (1/1 ×2), `atelet` (2/2 ×2), `atenet-egress`, `atenet-router`, `rustfs` all `Running` |
| `kagent` | `kagent` + `kagent-crds` | `1.0.1` | `True` | `kagent-controller`, `kagent-default`, `kagent-postgresql-0`, `kagent-tools`, `kagent-ui` all `1/1 Running`; `WorkerPool/kagent-default` `READY=1/1` (`gvisor-default`, `RESOLVED=True`) |
| `ego` | `ego` | `0.8.3` | `False` | **Upstream artifact nuance:** `oci://ghcr.io/triageagent-dev/charts/ego:0.8.3` returned `not found` on GHCR during reconciliation (unrelated to `agentgateway`/`xray`/`kagent`) |

> **Local LoadBalancer nuance:** Because `/tmp/cloud-provider-kind` was intentionally skipped for host isolation, `svc/agentgateway-external` remains `<pending>` for `EXTERNAL-IP` and is reached via `kubectl -n agentgateway-system port-forward svc/agentgateway-external 18080:80` using `http://xray.localtest.me:18080` (`*.localtest.me` resolves to `127.0.0.1`, preserving the `Host: xray.localtest.me` header matched by the `HTTPRoute`).

### Gateway Health & Auth Gate Proof

```http
$ curl -i -sS http://xray.localtest.me:18080/healthz
HTTP/1.1 200 OK
Content-Type: text/plain; charset=utf-8

ok

$ curl -i -sS -X POST http://xray.localtest.me:18080/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"hw3-check","version":"1.0"}}}'
HTTP/1.1 401 Unauthorized
Www-Authenticate: Bearer realm="x-ray"
Content-Type: text/plain; charset=utf-8

unauthorized
```

---

## Task 2 — Configure `x-ray` Multi-Tenant Auth (2 MCP Calls on `/mcp/admin`)

On first start with an empty `cells` store, `x-ray` creates a bootstrap `admin` agent (`tenants: ["*"]`) and prints its one-time token (`xat_...`) once to stdout (storing only its SHA-256 hash in a `MemoryCell`). The token was extracted into `.local/secrets/xray-admin.token` (`0600`) and used on `http://xray.localtest.me:18080/mcp/admin`:

### The 2 Required MCP Calls for `alwayson`

1. **`tenant_create`** — creates isolated tenant memory `/mcp/t/alwayson` (`map: mem.alwayson`):
   ```json
   {"name": "tenant_create", "arguments": {"tenant": "alwayson", "name": "Always-On Agent"}}
   ```
   Redacted response:
   ```json
   {
     "created": {"key": "alwayson", "name": "Always-On Agent", "created_at": "2026-12-09T09:55:32.726312546Z"},
     "endpoint": "/mcp/t/alwayson"
   }
   ```

2. **`agent_create`** — mints a scoped 30-day bearer token restricted to tenant `alwayson`:
   ```json
   {"name": "agent_create", "arguments": {"agent": "alwayson", "tenants": "alwayson", "ttl": "30d"}}
   ```
   Redacted response:
   ```json
   {
     "agent": "alwayson",
     "expires": "2027-01-08T09:55:32Z",
     "note": "shown once; X-Ray keeps only its hash",
     "token": "xat_Yax...<REDACTED>"
   }
   ```

### Second Tenant for Isolation Proof + Bootstrap Token Rotation

- Created tenant `team-b` (`"Team B Isolated"`, endpoint `/mcp/t/team-b`) and agent `agent-b` (`tenants: "team-b"`, `ttl: "30d"`, token `xat_bT9...<REDACTED>`).
- Rotated the `admin` token via `agent_rotate` so the initial pod-log bootstrap token is invalidated immediately.
- Verified Kubernetes storage: `kubectl -n xray get memorycells` shows 2 `x-ray-tenant` cells and 3 `x-ray-agent` cells (`admin`, `alwayson`, `agent-b`), where each `x-ray-agent` cell stores only `"hash": "<sha256>"` in `spec.data.record.bytes`.

---

## Task 3 — Connect `alwayson` to Remote Multi-Tenant Memory (2 Agent Parameters)

1. **Cluster Secret updated:** Re-ran `scripts/seed.sh` with `MCP_XRAY_TOKEN` populated from `.local/secrets/xray-alwayson.token`, updating Secret `alwayson/alwayson-xray` (`47` bytes) alongside `alwayson-gemini` and `alwayson-github`.
2. **Service catalog registered as a `mental_map` `MemoryCell`:** Built [`hw3/trial-triage-services.json`](hw3/trial-triage-services.json) (`ate-controller`, `ate-api-server`, `hw3-demo-api`) using the cluster's `nomic-embed` 256-dim sidecar (`xray graph servicemap`) and applied `MemoryCell/map-trial-triage-services` (`kind: mental_map`). Within 16 seconds `x-ray` logged:
   ```text
   INF registered in-memory snapshot bytes=9832 edges=2 map=trial-triage-services nodes=3 routable=true
   INF map registered from a cell bytes=9832 cell=map-trial-triage-services map=trial-triage-services oci=false
   ```
3. **Connected `alwayson` using the 2 remote-memory agent parameters:**
   ```bash
   alwayson \
     --kubeconfig="$PWD/.local/kubeconfig-abox" \
     --workspace=abox \
     --gemini --gemini-auth=apikey \
     --mcp-listen=127.0.0.1:8092 \
     --mcp-server="xray=http://xray.localtest.me:18080/mcp/t/alwayson" \
     --mcp-header="xray:Authorization=Bearer $(cat .local/secrets/xray-alwayson.token)" \
     --xray-map=trial-triage-services \
     --xray-memory-map=mem.alwayson
   ```
   *(In-cluster Deployment equivalent in [`alwayson/standalone/deployment.yaml`](alwayson/standalone/deployment.yaml): `--mcp-server=xray=http://xray.xray.svc.cluster.local/mcp/t/alwayson` + `MCP_XRAY_TOKEN` from Secret `alwayson-xray`.)*

   Startup log confirmation:
   ```json
   {"level":"info","component":"mcp-client","server":"xray","serverName":"recall-mcp","serverVersion":"0.1.0","tools":["forget","get_graph_impact","get_graph_node","get_graph_risk","get_graph_stats","get_skill","list_skills","recall","remember","search_graph","search_graph_docs","update_code_graph"],"message":"mcp server connected"}
   ```

---

## Task 4 — Memory Management Lifecycle Proofs (`Запамʼятати` / `Проаналізувати` / `Забути` + Isolation)

All cases below are automated and repeatable via [`scripts/run-hw3.sh`](scripts/run-hw3.sh) (`./scripts/run-hw3.sh verify`).

### 4a. Запамʼятати (`remember` + Live `alwayson` Event/Issue Persistence)

Stored three operational memories directly on `/mcp/t/alwayson` and triggered a live Kubernetes Warning event (`hw3-demo/hw3-demo-api` referencing nonexistent image tag `ghcr.io/agent-substrate/substrate/atecontroller:v0.4.1`):

1. **Keyed `reference` memory** (`project: "abox-cluster"`, `name: "ate-controller-image-runbook"`):
   - Approved tag `ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1`, noting `v0.4.1` does not exist on GHCR (`v0.4.0 -> v0.5.0`) and documenting the rollback procedure.
   - Returned `qn`: `mem.alwayson//memory/abox-cluster/ate-controller-image-runbook.md::ate-controller-image-runbook` (`expires: never`).
2. **Keyed `feedback` memory v1** (`project: "abox-cluster"`, `name: "maintenance-window-policy"`):
   - `"Policy v1: Hold non-critical abox upgrades until Sunday 02:00 UTC. Escalate critical blast-radius >= 0.5 incidents to #sre-triage immediately."`
3. **Free note with TTL** (`title: "Temporary ego chart pull workaround"`, `ttl: "7d"`, `attrs: "component=ego,status=temporary,env=abox"`):
   - Returned `qn`: `mem.alwayson//memory/20261209T095709.799Z-temporary-ego-chart-pull-workaround.md::...` (`expires: 2026-12-16T09:57:09Z`).
4. **Live `alwayson` Warning event & issue ingestion:**
   - `alwayson` ingested real Warning events for `ate-api-server` (`FailedMount`, `iss-1`, `iss-2`, `blast_radius: 0.85`) and `hw3-demo-api` (`Failed` `ErrImagePull`/`ImagePullBackOff`, `iss-3`, `blast_radius: 0.65`) and automatically persisted `event`, `issue`, `announcement`, and `usage` notes into `mem.alwayson`.

Inspecting Kubernetes `MemoryCell` CRDs (`kubectl -n xray get memorycells -o wide`) confirmed each note is stored as a `MemoryCell` (`kind: note`, `scope: private`, `spec.subject: mem.alwayson`) carrying both its structured JSON node (`spec.data.result`) and its precomputed 256-dim float32 embedding vector (`spec.data.vec`, 1024 bytes), with incremental embedding cache hits logged by `xray`:
```text
INF embedding recall index cache_hits=1 to_embed=1
INF recall index embedded cache_hits=1 embedded=1
```

### 4b. Проаналізувати (`recall` + Live `alwayson` `/api/chat` + Multi-Tenant Isolation)

1. **Hybrid semantic + keyword `recall` on `/mcp/t/alwayson`:**
   - Query `"which container image tag should ate-controller use and how to roll back ErrImagePull"` ranked `Agent Substrate ate-controller image tag policy` **#1**.
   - Query `"ate-api-server hw3-demo-api warning issue"` returned `issue iss-3` (`hw3-demo-api`, `ImagePullBackOff`), `Failed` (`ErrImagePull`), `announcement iss-3`, and `issue iss-1` (`ate-api-server`, `FailedMount`).

2. **Live `alwayson` `/api/chat` analysis (`gemini-3-flash-preview`):**
   - Tool calls issued autonomously: `xray_recall`, `get_issues(min_severity="critical")`, `get_services(query="abox")`, `xray_recall(query="maintenance window paging policy")`.
   - Synthesized response accurately combined stored memory and live cluster state:
     > *Approved Tag: `ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1` (`v0.4.1` missing on GHCR). Maintenance Window: Sunday 02:00 UTC; escalate critical blast radius ≥ 0.5 to `#sre-triage`. Active critical issues: `iss-3` (`hw3-demo-api`, blast radius 0.65, `ImagePullBackOff` on `v0.4.1` — `ate-controller` runbook applies directly), `iss-1`/`iss-2` (`ate-api-server`, blast radius 0.85, `FailedMount` on `servicedns`).*

3. **Multi-tenant isolation proof (`agent-b` scoped to `team-b`):**
   - `POST http://xray.localtest.me:18080/mcp/t/alwayson` with `Authorization: Bearer <agent-b-token>` -> **`HTTP 401 Unauthorized`** (`Www-Authenticate: Bearer realm="x-ray"`, body `unauthorized`).
   - `POST http://xray.localtest.me:18080/mcp/admin` with `Authorization: Bearer <agent-b-token>` -> **`HTTP 401 Unauthorized`**.
     > **Observed `x-ray 2.12.0` security detail:** Instead of returning `403 Forbidden`, `x-ray 2.12.0` returns `401 Unauthorized` on ungranted tenant/admin access so a caller cannot enumerate valid tenant keys or distinguish missing grants from invalid tokens.
   - `POST http://xray.localtest.me:18080/mcp/t/team-b` with `Authorization: Bearer <agent-b-token>` -> **`HTTP 200 OK`**, and `recall("ate-controller maintenance window hw3-demo-api")` returns **`count: 0, notes: []`** on isolated map `mem.team-b` — zero cross-tenant leakage.

### 4c. Забути (`forget` & Keyed Supersede)

1. **Keyed supersede (`remember` on same `project` + `name`):**
   - Second `remember` on `project: "abox-cluster"`, `name: "maintenance-window-policy"` replaced Policy v1 in-place with Policy v2:
     > *"Policy v2 (supersedes v1): Maintenance window moved to Saturday 04:00 UTC. Escalate critical blast-radius >= 0.5 incidents to #platform-oncall instead of #sre-triage."*
2. **Explicit `forget` by `qn`:**
   - Called `forget(qn="mem.alwayson//memory/20261209T095709.799Z-temporary-ego-chart-pull-workaround.md::...")`.
   - Note count on `mem.alwayson` dropped `16 -> 15`, and Kubernetes `MemoryCell/n-a967664670b00dcd4429fb2e56ad16` was hard-deleted from namespace `xray`.
3. **Post-mutation verification (`recall` + live `/api/chat`):**
   - `recall("maintenance window escalation channel paging policy")` returned **Policy v2** (`Saturday 04:00 UTC`, `#platform-oncall`); Policy v1 (`Sunday 02:00 UTC`) no longer appears.
   - `recall("Temporary ego chart pull workaround 0.8.3", limit=20)` returned **0** matching ego notes.
   - Follow-up `alwayson` `/api/chat` (`gemini-3-flash-preview`) confirmed:
     > *"The maintenance window is scheduled for Saturday at 04:00 UTC, with critical incidents escalating to the `#platform-oncall` paging channel. No temporary ego workaround note was found in the memory records."*

---

## Task 5 — Engineering Comparison of Agent Memory Architectures

| Dimension | `x-ray` (`2.12.0` in `abox`) | `aywengo/claude-memory-compiler` | Homework 1 (`aywengo/fwdays-agents-homework`, OpenClaw) |
|---|---|---|---|
| **Primary Storage** | Kubernetes `MemoryCell` CRDs (`xray.triageagent.dev/v1` in etcd; SQLite optional locally). Binary 256-dim float32 vectors + JSON payloads embedded on CRDs; optional `flush_dir` Markdown mirror. | Plain Git-friendly Markdown files: `daily/YYYY-MM-DD.md`, compiled `knowledge/concepts/`, `connections/`, `qa/`, and a structured `index.md`. | Per-agent OpenClaw workspace Markdown files: `MEMORY.md` + `memory/*.md` snapshots (e.g. `memory/tou-proposal.md`) inside `.local/` Docker volume. |
| **Write / Ingestion Path** | Synchronous MCP `remember` calls (keyed `project`+`name` supersede, or free notes with `attrs` + `ttl`) from live agents (`alwayson` events/issues/usage) + `mental_map` snapshots. | Asynchronous Claude Code hooks (`SessionEnd`, `PreCompact`) -> background `flush.py` (Claude Agent SDK) extracts decisions/gotchas to daily log -> `compile.py` synthesizes cross-referenced concept articles (auto after 18:00 or manual). | In-conversation agent file writes guided by prompt rules and the `memory-hygiene` skill, plus scheduled monthly archival automation (`scripts/setup_automations.sh`). |
| **Memory Taxonomy** | CoALA-inspired typed memories & graph kinds: `user`, `feedback`, `project`, `reference` keyed notes; `event`, `issue`, `announcement`, `usage`, `reflection` free notes; `mental_map` (Tree-sitter code/manifest & service dependency graphs); `x-ray-tenant`/`x-ray-agent`. | Hierarchical knowledge wiki: raw daily conversation logs -> compiled `concepts/`, cross-concept `connections/`, and `qa/` (`--file-back` saves query answers back into the KB). | Flat curated workspace memory (`MEMORY.md` durable user preferences like min battery SoC 25%) + ephemeral workflow state files (`memory/tou-proposal.md`) + monthly archive files. |
| **Retrieval Mechanism** | Hybrid 256-dim HNSW cosine similarity (`nomic-embed` local sidecar) + trigram lexical search fused via **Reciprocal Rank Fusion (RRF, `k=60`)** + optional steepest-drop (`cutoff`) tail pruning, plus graph traversal (`get_graph_node`, `get_graph_impact`, `get_graph_risk`). | **Index-guided LLM retrieval (zero vector DB / zero embeddings):** `SessionStart` hook injects `index.md`; `query.py` lets the LLM read `index.md` and select exact concept articles by meaning. | Full-file / targeted file reads of `MEMORY.md` and `memory/*.md` scoped to each agent's isolated OpenClaw workspace. |
| **Multi-Tenancy & Auth** | Native `/mcp/admin` control plane: isolated `/mcp/t/<tenant>` endpoints (`mem.<tenant>` maps), per-agent SHA-256 hashed bearer tokens (`xat_...`), explicit tenant grants, TTL expiry, instant `agent_rotate`/`agent_revoke_grant`. | Single-user local filesystem (per-project or personal repo); access control relies on OS/Git permissions. | Per-agent workspace isolation inside one OpenClaw gateway (3 distinct agent dirs: `dispatcher`, `weather-cast`, `trader`); no external multi-tenant memory API. |
| **Forgetting, Superseding & Hygiene** | First-class `forget` (by `project`+`name` or `qn` -> hard-deletes `MemoryCell`), atomic keyed supersede (`remember` on same `project`+`name`), automatic TTL expiration (`7d`, `30d`, `never`) & retention sweep. | `lint.py` runs **7 health checks** (broken links, orphan articles, contradictions, staleness — structural checks free, semantic checks via LLM); manual/compiled pruning and Git history for rollback. | Skill-driven `memory-hygiene` conventions + scheduled monthly archival cron (preserves history without silent deletion, relies on LLM discipline). |
| **Operational Footprint** | Medium: K8s cluster/CRDs + `xray` Go server + local `nomic-embed` sidecar (or SQLite + embedder locally); sub-second incremental index updates, zero external SaaS DB needed. | Very low: Python (`uv`) + local Markdown + Claude Agent SDK (covered by personal Claude subscription, zero API billing or DB containers). | Low: Docker Compose (`openclaw` + 3 Python MCP servers + Grafana LGTM); zero extra DB for memory. |
| **Scaling Sweet Spot** | Multi-agent production/team clusters, thousands of operational events/runbooks + large codebases/service graphs requiring blast-radius traversal and strict tenant boundaries. | Personal engineering knowledge base (**50–500 concept articles** where an LLM reading `index.md` beats naive cosine RAG; RAG only needed past ~2,000 articles). | Small, tightly scoped multi-agent assistants (2–5 domain agents) with low-volume human-readable preferences and short-lived workflow handoffs. |

### Engineering Takeaways

1. **Why `x-ray` wins for always-on cluster operations:** An always-on SRE agent generates continuous high-frequency `event`/`issue`/`usage` streams across multiple services and teams. Storing these as Kubernetes `MemoryCell` CRDs with TTL expiry, atomic keyed supersedes, SHA-256-hashed per-tenant tokens, and hybrid HNSW+trigram RRF search — alongside Tree-sitter code/service graphs (`get_graph_impact`) — solves concurrency, isolation, and scale that flat Markdown files cannot handle safely.
2. **Where `claude-memory-compiler` shines over `x-ray`:** For a single developer's evolving mental model across coding sessions (50–500 concepts), compiling raw session transcripts into cross-linked Markdown wiki pages and running `lint.py` contradiction/staleness audits produces higher conceptual synthesis and human auditability with zero embedding/DB infrastructure. Notably, `x-ray` bridges this gap with optional `flush_dir` Markdown mirroring for Claude Code projects.
3. **Where Homework 1's OpenClaw Markdown memory fits best:** For deterministic personal automation (home solar/weather/net-billing reports), small human-editable `MEMORY.md` + `memory/*.md` state files inside isolated per-agent workspaces are transparent, trivially debuggable, and require zero additional services — until cross-agent shared memory, semantic search at scale, or multi-tenant token boundaries are needed.

---

## Repeatable Verification & Cleanup

```bash
# Start local agentgateway port-forward (18080:80) + alwayson (127.0.0.1:8092)
./scripts/run-hw3.sh start

# Run automated end-to-end verification (Tasks 1-4, all tokens redacted)
./scripts/run-hw3.sh verify

# Stop local background processes (keeps abox KinD cluster running for Lab 4)
./scripts/run-hw3.sh stop

# Stop processes and remove scratch namespace hw3-demo (add --destroy-cluster to tear down abox)
./scripts/run-hw3.sh clean
```
