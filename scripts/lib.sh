#!/usr/bin/env bash
# Shared helpers and the single source of truth for every version pin.
# Sourced by up.sh, e2e.sh and down.sh. Do not execute directly.
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash: stop rewriting /paths in kubectl/helm arguments

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- Cluster ---------------------------------------------------------------
CLUSTER_NAME="agw-registry"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
# Default node image of kind v0.33.0 (pkg/apis/config/defaults/image.go), pinned by tag and digest.
KIND_NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"

# --- Gateway API and agentgateway ------------------------------------------
GATEWAY_API_VERSION="1.7.0"
GATEWAY_API_CRDS_URL="https://github.com/kubernetes-sigs/gateway-api/releases/download/v${GATEWAY_API_VERSION}/standard-install.yaml"
AGW_CRDS_CHART="oci://cr.agentgateway.dev/charts/agentgateway-crds"
AGW_CHART="oci://cr.agentgateway.dev/charts/agentgateway"
AGW_CHART_VERSION="v1.8.1"
AGW_NS="agentgateway-system"
AGW_CONTROLLER_DEPLOY="agentgateway"
AGW_PROXY_DEPLOY="agentgateway-proxy"
AGW_PROXY_SVC="agentgateway-proxy"

# --- agentregistry ---------------------------------------------------------
AR_CHART="oci://ghcr.io/agentregistry-dev/agentregistry/charts/agentregistry"
AR_CHART_VERSION="0.4.0"
AR_NS="agentregistry"
AR_DEPLOY="agentregistry"
AR_PG_DEPLOY="agentregistry-postgresql"   # bundled PostgreSQL deployment; verified in up.sh output
AR_SVC="agentregistry"
AR_HTTP_PORT="12121"

# --- Demo workload ---------------------------------------------------------
# Upstream moving tag :main resolved to this multi-arch index digest (docker buildx imagetools inspect).
DEMO_MCP_IMAGE="ghcr.io/peterj/mcp-website-fetcher:main@sha256:7213a9a0c7e07b8b1d827beb8a525caa45b2493929b48a4483d4aa3272be61d4"
DEMO_NS="demo"
DEMO_MCP_DEPLOY="mcp-website-fetcher"
E2E_CLIENT_POD="e2e-client"
CURL_IMAGE="curlimages/curl:8.18.0@sha256:d94d07ba9e7d6de898b6d96c1a072f6f8266c687af78a74f380087a0addf5d17"
# Secured route /mcp-secure (manifests/demo/mcp-secure.yaml). The API key lives only in this Secret, which
# ensure_mcp_secure_key creates at run time; nothing secret is committed.
MCP_SECURE_SECRET="mcp-secure-apikey"
MCP_SECURE_SECRET_KEY="api-key"

# --- kagent profile (Ollama + kagent; no API keys) ---------------------------
# Ollama image pinned by tag and digest (docker buildx imagetools inspect ollama/ollama:0.40.19).
OLLAMA_IMAGE="ollama/ollama:0.40.19@sha256:7e8c7ba387b11b09dcce1eff1118b1ab433564ed263434a7730c209f2ee346f4"
# Small CPU model (~400 MB). Swap with e.g. LLM_MODEL=llama3.2:1b; see README.
LLM_MODEL="qwen2.5:0.5b"
LLM_NS="llm"
OLLAMA_DEPLOY="ollama"
# kagent 0.10.x is the only line the agentregistry runtime supports (v1.0+ is incompatible).
KAGENT_CHART_VERSION="0.10.7"
KAGENT_CRDS_CHART="oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds"
KAGENT_CHART="oci://ghcr.io/kagent-dev/kagent/helm/kagent"
KAGENT_NS="kagent"
KAGENT_CONTROLLER_DEPLOY="kagent-controller"
KAGENT_UI_DEPLOY="kagent-ui"
KAGENT_PG_DEPLOY="kagent-postgresql"
KAGENT_CONTROLLER_PORT="8083"
KAGENT_MODEL_CONFIG="lab-model"
KAGENT_MCP_SERVER="gateway-fetch"
KAGENT_AGENT="lab-agent"
# Long waits: the model pull and first CPU inference are slow.
LLM_ROLLOUT_TIMEOUT="900s"
KAGENT_ROLLOUT_TIMEOUT="600s"

# --- Timeouts (seconds) ----------------------------------------------------
ROLLOUT_TIMEOUT="300s"
ROUTE_POLL_TIMEOUT=120
E2E_LLM_TIMEOUT="${E2E_LLM_TIMEOUT:-300}"    # per LLM request, seconds (CPU inference is slow)
E2E_AGENT_TIMEOUT="${E2E_AGENT_TIMEOUT:-300}" # per A2A call, seconds
E2E_RATE_BURST_REQUESTS=30                    # authenticated requests fired in the rate-limit burst (limit is 5/s + burst 5)
E2E_RATE_REFILL_TIMEOUT=30                    # seconds to wait for the /mcp-secure bucket to refill after the burst
E2E_LLM_BURST_REQUESTS=30                     # parallel /v1 requests in the LLM request-limit burst (limit is 5/s + burst 5)

# /v1 prompt guard (profiles/kagent/manifests/llm-policies.yaml). The trigger is a made-up marker, not personal data.
LLM_GUARD_TRIGGER="LAB-FORBIDDEN-PHRASE"
LLM_GUARD_MESSAGE="Request blocked by the lab prompt guard."

# --- Helpers ----------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# kc <kubectl args...>: kubectl pinned to this cluster's context.
kc() { kubectl --context "${KUBE_CONTEXT}" "$@"; }

# hc <helm args...>: helm pinned to this cluster's context.
hc() { helm --kube-context "${KUBE_CONTEXT}" "$@"; }

# render <file>: print a manifest with @PLACEHOLDER@ tokens replaced by pins from this file.
render() {
  sed -e "s|@DEMO_MCP_IMAGE@|${DEMO_MCP_IMAGE}|g" \
      -e "s|@CURL_IMAGE@|${CURL_IMAGE}|g" \
      -e "s|@OLLAMA_IMAGE@|${OLLAMA_IMAGE}|g" \
      -e "s|@LLM_MODEL@|${LLM_MODEL}|g" \
      -e "s|@LLM_GUARD_TRIGGER@|${LLM_GUARD_TRIGGER}|g" \
      -e "s|@LLM_GUARD_MESSAGE@|${LLM_GUARD_MESSAGE}|g" "$1"
}

# apply_manifest <file>: render and server-side apply one manifest file.
apply_manifest() { render "${REPO_ROOT}/$1" | kc apply --server-side --force-conflicts -f -; }

# rollout_ok <namespace> <deployment>: fail with a clear message when the rollout does not finish.
rollout_ok() {
  local timeout="${3:-${ROLLOUT_TIMEOUT}}"
  kc -n "$1" rollout status "deployment/$2" --timeout="${timeout}" \
    || die "deployment/$2 in namespace $1 did not become ready within ${timeout}"
}

# poll <timeout_seconds> <description> <command...>: retry a command once per second until it succeeds.
poll() {
  local timeout="$1" what="$2"; shift 2
  local i
  for ((i = 0; i < timeout; i++)); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "timed out after ${timeout}s waiting for: ${what}"
}

# ensure_mcp_secure_key: create the API key Secret once, with a random 48-hex-character key.
# Re-runs keep the existing key, so clients and the E2E keep working. The key is never printed.
ensure_mcp_secure_key() {
  if kc -n "${DEMO_NS}" get secret "${MCP_SECURE_SECRET}" >/dev/null 2>&1; then
    log "API key Secret ${MCP_SECURE_SECRET} exists; keeping its key"
    return 0
  fi
  local key
  key="$(openssl rand -hex 24)" || die "could not generate an API key (is openssl on PATH?)"
  [[ -n "${key}" ]] || die "openssl returned an empty API key"
  log "Creating API key Secret ${MCP_SECURE_SECRET} (value not printed)"
  kc -n "${DEMO_NS}" create -f - >/dev/null <<EOF || die "creating Secret ${MCP_SECURE_SECRET} failed"
apiVersion: v1
kind: Secret
metadata:
  name: ${MCP_SECURE_SECRET}
  namespace: ${DEMO_NS}
  labels:
    app: mcp-secure
type: Opaque
stringData:
  ${MCP_SECURE_SECRET_KEY}: ${key}
EOF
}

# mcp_secure_key: print the current API key read back from the Secret (for scripts; never log the output).
mcp_secure_key() {
  kc -n "${DEMO_NS}" get secret "${MCP_SECURE_SECRET}" -o jsonpath="{.data.${MCP_SECURE_SECRET_KEY}}" | base64 -d
}

# apply_demo: idempotently apply the demo MCP server, the open /mcp route, and the secured /mcp-secure route
# with its API key Secret and policies. Called by up.sh and e2e.sh.
apply_demo() {
  apply_manifest manifests/demo/mcp-server.yaml
  apply_manifest manifests/demo/mcp-backend.yaml
  ensure_mcp_secure_key
  apply_manifest manifests/demo/mcp-secure.yaml
}

# apply_llm_policies: idempotently apply the prompt guard and request limit on the /v1 route (ollama-v1, ns llm).
# Called by up.sh (kagent profile) and by profiles/kagent/e2e.sh. Needs the /v1 route to exist first.
apply_llm_policies() {
  apply_manifest profiles/kagent/manifests/llm-policies.yaml
}

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; }

# parse_profile <name>: print the profile name when valid (core or kagent); default core.
parse_profile() {
  case "${1:-core}" in
    core|kagent) printf '%s' "${1:-core}" ;;
    *) die "unknown profile '$1' (use core or kagent)" ;;
  esac
}

# native_path <path>: convert a POSIX path to a form Windows binaries (kind.exe) can open.
# Uses cygpath -m (C:/...) under Git Bash; returns the path unchanged elsewhere.
native_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}
