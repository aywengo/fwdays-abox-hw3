#!/usr/bin/env bash
# Repeatable Homework 3 runner & verifier for isolated abox (kagent-1.0) + multi-tenant x-ray + alwayson.
#
# Usage:
#   ./scripts/run-hw3.sh start    # Start agentgateway port-forward (18080:80) and local alwayson (127.0.0.1:8092)
#   ./scripts/run-hw3.sh verify   # Run end-to-end verification (Tasks 1-4: auth, remember, recall, isolation, supersede, forget, /api/chat)
#   ./scripts/run-hw3.sh stop     # Stop local port-forward and alwayson processes (leaves abox cluster running for Lab 4)
#   ./scripts/run-hw3.sh clean    # Stop processes and delete demo namespace hw3-demo (add --destroy-cluster to also tear down abox)
#
# Strict host isolation:
#   - Uses ONLY .local/kubeconfig-abox and .local/bin (never touches ~/.kube/config, ~/.bashrc, or other kind clusters).
#   - Never prints raw secrets or bearer tokens (redacted as xat_...<REDACTED>).
set -euo pipefail
umask 077

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${REPO_ROOT}/.local/bin:${PATH}"
KCFG="${REPO_ROOT}/.local/kubeconfig-abox"
LOCAL_DIR="${REPO_ROOT}/.local"
SECRETS_DIR="${LOCAL_DIR}/secrets"
PIDS_DIR="${LOCAL_DIR}/pids"
LOGS_DIR="${LOCAL_DIR}/logs"

GATEWAY_PORT="${GATEWAY_PORT:-18080}"
ALWAYSON_PORT="${ALWAYSON_PORT:-8092}"
XRAY_BASE_URL="http://xray.localtest.me:${GATEWAY_PORT}"
ALWAYSON_BIN="${ALWAYSON_BIN:-/Users/roman/orca/workspaces/fwdays-alwayson/hw2-alwayson/bin/alwayson}"
ENV_FILE="${ENV_FILE:-/Users/roman/devops/fwdays-alwayson/.env}"

mkdir -p "${SECRETS_DIR}" "${PIDS_DIR}" "${LOGS_DIR}"
chmod 700 "${LOCAL_DIR}" "${SECRETS_DIR}"

log() { echo "[$(date '+%H:%M:%S')] hw3: $*"; }

load_env() {
  if [ -f "${REPO_ROOT}/.env" ]; then
    set -a
    # shellcheck disable=SC1090
    source "${REPO_ROOT}/.env"
    set +a
  elif [ -f "${ENV_FILE}" ]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
  fi
}

require_kubeconfig() {
  if [ ! -f "${KCFG}" ]; then
    echo "ERROR: ${KCFG} not found. Run tofu apply in bootstrap/ first." >&2
    exit 1
  fi
}

start_gateway_pf() {
  if curl -fsS "${XRAY_BASE_URL}/healthz" >/dev/null 2>&1; then
    log "agentgateway port-forward already reachable at ${XRAY_BASE_URL}"
    return 0
  fi
  log "Starting port-forward svc/agentgateway-external ${GATEWAY_PORT}:80..."
  kubectl --kubeconfig "${KCFG}" -n agentgateway-system port-forward \
    svc/agentgateway-external "${GATEWAY_PORT}:80" \
    > "${LOGS_DIR}/port-forward-gateway.log" 2>&1 &
  echo $! > "${PIDS_DIR}/port-forward-gateway.pid"

  for _ in $(seq 1 25); do
    if curl -fsS "${XRAY_BASE_URL}/healthz" >/dev/null 2>&1; then
      log "x-ray reachable via agentgateway at ${XRAY_BASE_URL}/healthz"
      return 0
    fi
    sleep 0.5
  done
  echo "ERROR: timed out waiting for ${XRAY_BASE_URL}/healthz" >&2
  exit 1
}

start_alwayson() {
  if curl -fsS "http://127.0.0.1:${ALWAYSON_PORT}/api/issues" >/dev/null 2>&1; then
    log "alwayson already listening on http://127.0.0.1:${ALWAYSON_PORT}"
    return 0
  fi
  if [ ! -x "${ALWAYSON_BIN}" ]; then
    echo "ERROR: alwayson binary not found at ${ALWAYSON_BIN} (set ALWAYSON_BIN)" >&2
    exit 1
  fi
  if [ ! -f "${SECRETS_DIR}/xray-alwayson.token" ]; then
    echo "ERROR: ${SECRETS_DIR}/xray-alwayson.token not found. Run tenant/agent setup first." >&2
    exit 1
  fi

  load_env
  local xray_token
  xray_token="$(cat "${SECRETS_DIR}/xray-alwayson.token")"

  local extra_args=()
  if [ -n "${GEMINI_API_KEY:-}" ]; then
    extra_args+=(--gemini --gemini-auth=apikey)
  fi

  log "Starting alwayson on http://127.0.0.1:${ALWAYSON_PORT} -> ${XRAY_BASE_URL}/mcp/t/alwayson ..."
  "${ALWAYSON_BIN}" \
    --kubeconfig="${KCFG}" \
    --workspace=abox \
    "${extra_args[@]}" \
    --mcp-listen="127.0.0.1:${ALWAYSON_PORT}" \
    --mcp-server="xray=${XRAY_BASE_URL}/mcp/t/alwayson" \
    --mcp-header="xray:Authorization=Bearer ${xray_token}" \
    --xray-map=trial-triage-services \
    --xray-memory-map=mem.alwayson \
    --log-format=json \
    --log-level=info \
    > "${LOGS_DIR}/alwayson.log" 2>&1 &
  echo $! > "${PIDS_DIR}/alwayson.pid"

  for _ in $(seq 1 25); do
    if curl -fsS "http://127.0.0.1:${ALWAYSON_PORT}/api/issues" >/dev/null 2>&1; then
      log "alwayson ready on http://127.0.0.1:${ALWAYSON_PORT}"
      return 0
    fi
    sleep 0.5
  done
  echo "ERROR: timed out waiting for alwayson on 127.0.0.1:${ALWAYSON_PORT}" >&2
  exit 1
}

stop_procs() {
  for name in alwayson port-forward-gateway; do
    local pidfile="${PIDS_DIR}/${name}.pid"
    if [ -f "${pidfile}" ]; then
      local pid
      pid="$(cat "${pidfile}")"
      if kill -0 "${pid}" 2>/dev/null; then
        kill "${pid}" 2>/dev/null || true
        log "Stopped ${name} (pid ${pid})"
      fi
      rm -f "${pidfile}"
    fi
  done
}

verify_all() {
  require_kubeconfig
  start_gateway_pf
  start_alwayson
  load_env

  log "1) Checking strict host isolation..."
  local default_ctx abox_ctx
  default_ctx="$(KUBECONFIG="${HOME}/.kube/config" kubectl config current-context)"
  abox_ctx="$(KUBECONFIG="${KCFG}" kubectl config current-context)"
  echo "   host default context = ${default_ctx} (untouched)"
  echo "   abox kubeconfig ctx  = ${abox_ctx}"

  log "2) Checking unauthenticated POST ${XRAY_BASE_URL}/mcp (expect 401)..."
  local unauth_code
  unauth_code="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "${XRAY_BASE_URL}/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"hw3-verify","version":"1.0"}}}')"
  echo "   unauthenticated /mcp HTTP status = ${unauth_code}"
  [ "${unauth_code}" = "401" ] || { echo "ERROR: expected 401, got ${unauth_code}" >&2; exit 1; }

  log "3) Running Task 4 MCP lifecycle (remember -> recall -> isolation -> supersede -> forget)..."
  XRAY_BASE_URL="${XRAY_BASE_URL}" SECRETS_DIR="${SECRETS_DIR}" python3 - <<'PY'
import json, os, re, urllib.request, urllib.error

base = os.environ["XRAY_BASE_URL"]
secrets_dir = os.environ["SECRETS_DIR"]

with open(os.path.join(secrets_dir, "xray-alwayson.token")) as f:
    tok_a = f.read().strip()
with open(os.path.join(secrets_dir, "xray-agent-b.token")) as f:
    tok_b = f.read().strip()

def redact(s):
    return re.sub(r'\b(xat|xr)_[A-Za-z0-9_-]{6,}', lambda m: m.group(0)[:7] + '...<REDACTED>', s)

def mcp_call(url, token, method, params=None, req_id=1, session_id=None):
    payload = {"jsonrpc": "2.0", "id": req_id, "method": method}
    if params is not None:
        payload["params"] = params
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "Authorization": f"Bearer {token}",
    }
    if session_id:
        headers["Mcp-Session-Id"] = session_id
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            sid = resp.headers.get("Mcp-Session-Id") or session_id
            body = resp.read().decode()
            if "text/event-stream" in resp.headers.get("Content-Type", ""):
                data_lines = [l[5:].strip() for l in body.splitlines() if l.startswith("data:")]
                parsed = json.loads(data_lines[-1])
            else:
                parsed = json.loads(body) if body.strip() else {}
            return resp.status, sid, parsed
    except urllib.error.HTTPError as e:
        return e.code, session_id, {"http_error": e.code, "body": e.read().decode(errors="replace").strip()}

url_a = f"{base}/mcp/t/alwayson"
url_b = f"{base}/mcp/t/team-b"
_, sid_a, _ = mcp_call(url_a, tok_a, "initialize", {
    "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "hw3-verify", "version": "1.0"}
}, 1)

# 4a) Remember keyed reference, keyed feedback v1, and temporary free note
_, sid_a, r_ref = mcp_call(url_a, tok_a, "tools/call", {
    "name": "remember",
    "arguments": {
        "project": "abox-cluster",
        "name": "ate-controller-image-runbook",
        "type": "reference",
        "title": "Agent Substrate ate-controller image tag policy",
        "description": "Approved container image tags and rollback procedure for ate-controller in ate-system",
        "text": "In the abox cluster, ate-controller in namespace ate-system must run ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1. Tag v0.4.1 does not exist on GHCR (releases jumped v0.4.0 -> v0.5.0). If ErrImagePull occurs, verify the HelmRelease ate-system/substrate digest and roll back to v1.0.1."
    }
}, 2, sid_a)
print("   remember(reference):", redact(r_ref["result"]["content"][0]["text"]).splitlines()[4].strip())

_, sid_a, r_v1 = mcp_call(url_a, tok_a, "tools/call", {
    "name": "remember",
    "arguments": {
        "project": "abox-cluster",
        "name": "maintenance-window-policy",
        "type": "feedback",
        "title": "Cluster maintenance window and paging policy",
        "description": "Preferred maintenance window and escalation channel for abox cluster warnings",
        "text": "Policy v1: Hold non-critical abox upgrades until Sunday 02:00 UTC. Escalate critical blast-radius >= 0.5 incidents to #sre-triage immediately."
    }
}, 3, sid_a)
print("   remember(feedback v1): stored")

_, sid_a, r_tmp = mcp_call(url_a, tok_a, "tools/call", {
    "name": "remember",
    "arguments": {
        "title": "Temporary ego chart pull workaround",
        "attrs": "component=ego,status=temporary,env=abox",
        "ttl": "7d",
        "text": "Temporary note: oci://ghcr.io/triageagent-dev/charts/ego:0.8.3 returned not found on GHCR during initial Flux sync. Revisit once upstream publishes 0.8.3 or updates releases/ego.yaml."
    }
}, 4, sid_a)
tmp_qn = json.loads(r_tmp["result"]["content"][0]["text"])["qn"]
print("   remember(free note): qn =", tmp_qn)

# 4b) Recall + multi-tenant isolation
_, sid_a, r_rec = mcp_call(url_a, tok_a, "tools/call", {
    "name": "recall",
    "arguments": {"query": "ate-controller container image tag rollback ErrImagePull", "limit": 5}
}, 5, sid_a)
rec_data = json.loads(r_rec["result"]["content"][0]["text"])
assert any(n.get("attrs", {}).get("name") == "ate-controller-image-runbook" for n in rec_data["notes"]), "runbook not recalled!"
print(f"   recall(/mcp/t/alwayson): {rec_data['count']} notes returned, top hit = {rec_data['notes'][0]['title']}")

code_cross, _, _ = mcp_call(url_a, tok_b, "initialize", {
    "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "hw3-intruder", "version": "1.0"}
}, 1)
assert code_cross in (401, 403, 404), f"Expected cross-tenant rejection, got {code_cross}"
print(f"   cross-tenant isolation: agent-b -> /mcp/t/alwayson rejected with HTTP {code_cross}")

code_b, sid_b, _ = mcp_call(url_b, tok_b, "initialize", {
    "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "hw3-team-b", "version": "1.0"}
}, 1)
assert code_b == 200
_, sid_b, r_b = mcp_call(url_b, tok_b, "tools/call", {
    "name": "recall", "arguments": {"query": "ate-controller maintenance window", "limit": 5}
}, 2, sid_b)
b_data = json.loads(r_b["result"]["content"][0]["text"])
assert b_data["count"] == 0, f"Expected 0 notes for team-b, got {b_data['count']}"
print("   cross-tenant isolation: agent-b -> /mcp/t/team-b recall count = 0")

# 4c) Supersede keyed note v1 -> v2, and forget temporary free note
_, sid_a, _ = mcp_call(url_a, tok_a, "tools/call", {
    "name": "remember",
    "arguments": {
        "project": "abox-cluster",
        "name": "maintenance-window-policy",
        "type": "feedback",
        "title": "Cluster maintenance window and paging policy (v2)",
        "description": "Updated maintenance window and escalation channel for abox cluster warnings",
        "text": "Policy v2 (supersedes v1): Maintenance window moved to Saturday 04:00 UTC. Escalate critical blast-radius >= 0.5 incidents to #platform-oncall instead of #sre-triage."
    }
}, 6, sid_a)
_, sid_a, _ = mcp_call(url_a, tok_a, "tools/call", {"name": "forget", "arguments": {"qn": tmp_qn}}, 7, sid_a)

_, sid_a, r_pol = mcp_call(url_a, tok_a, "tools/call", {
    "name": "recall", "arguments": {"query": "maintenance window escalation channel paging policy", "limit": 5}
}, 8, sid_a)
pol_notes = json.loads(r_pol["result"]["content"][0]["text"])["notes"]
pol = next(n for n in pol_notes if n.get("attrs", {}).get("name") == "maintenance-window-policy")
assert "Policy v2" in pol["text"] and "Sunday 02:00 UTC" not in pol["text"], "Supersede failed!"
print("   keyed supersede verified: v2 active, v1 replaced")

_, sid_a, r_ego = mcp_call(url_a, tok_a, "tools/call", {
    "name": "recall", "arguments": {"query": "Temporary ego chart pull workaround 0.8.3", "limit": 20}
}, 9, sid_a)
ego_notes = json.loads(r_ego["result"]["content"][0]["text"])["notes"]
assert not any("ego" in (n.get("title", "") + n.get("text", "")).lower() for n in ego_notes), "Forgotten note still returned!"
print("   forget verified: temporary ego note removed from recall")
PY

  log "4) MemoryCell CRDs in namespace xray:"
  kubectl --kubeconfig "${KCFG}" -n xray get memorycells --no-headers | awk '{c[$2]++} END {for (k in c) printf "   %-22s %d\n", k, c[k]}' | sort

  if [ -n "${GEMINI_API_KEY:-}" ]; then
    log "5) Live alwayson /api/chat check (using GEMINI_API_KEY + xray_recall)..."
    curl -sS -N --max-time 90 -X POST "http://127.0.0.1:${ALWAYSON_PORT}/api/chat" \
      -H 'Content-Type: application/json' \
      -d '{"messages":[{"role":"user","text":"Use xray_recall to state in 2 sentences our current maintenance window and paging channel, and whether any temporary ego workaround note exists."}]}' \
      | grep -E '^data: ' | tail -n 3
  else
    log "5) Skipping live /api/chat check (GEMINI_API_KEY not set)."
  fi

  log "ALL HOMEWORK 3 CHECKS PASSED."
}

clean_all() {
  stop_procs
  if [ -f "${KCFG}" ]; then
    kubectl --kubeconfig "${KCFG}" delete namespace hw3-demo --ignore-not-found >/dev/null 2>&1 || true
    log "Deleted scratch namespace hw3-demo (if present)"
  fi
  if [ "${1:-}" = "--destroy-cluster" ]; then
    log "Destroying isolated abox cluster via tofu destroy..."
    (cd "${REPO_ROOT}/bootstrap" && KUBECONFIG="${KCFG}" tofu destroy -auto-approve)
    rm -rf "${LOCAL_DIR}/kubeconfig-abox" "${SECRETS_DIR}" "${PIDS_DIR}" "${LOGS_DIR}" "${LOCAL_DIR}/maps"
    log "Destroyed abox cluster and cleared runtime state (host ~/.kube/config untouched)"
  else
    log "Left abox cluster running for reuse (pass --destroy-cluster to tear it down)"
  fi
}

case "${1:-help}" in
  start)
    require_kubeconfig
    start_gateway_pf
    start_alwayson
    ;;
  verify)
    verify_all
    ;;
  stop)
    stop_procs
    ;;
  clean)
    clean_all "${2:-}"
    ;;
  *)
    echo "Usage: $0 {start|verify|stop|clean [--destroy-cluster]}" >&2
    exit 1
    ;;
esac
