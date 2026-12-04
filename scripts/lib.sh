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
# Secured route /mcp-secure (manifests/demo/mcp-secure.yaml): Keycloak JWT, role check and rate limit.
MCP_AUDIENCE="lab-mcp"            # token audience the gateway requires (Keycloak audience mapper)
MCP_ROLE="mcp-user"               # realm role a caller needs for /mcp-secure
# Objects of the retired API-key design (v0.4.0). apply_demo deletes them, so an upgraded cluster does not keep them.
LEGACY_MCP_SECURE_SECRET="mcp-secure-apikey"
LEGACY_MCP_SECURE_POLICY="mcp-secure-apikey"

# --- Keycloak (OIDC provider for /mcp-secure; dev mode, see README) ---------
# Keycloak 26.8.2 is the newest 26.x tag on quay.io, pinned by its index digest (docker buildx imagetools inspect).
KEYCLOAK_IMAGE="quay.io/keycloak/keycloak:26.8.2@sha256:7e66a96e4739239070aeaf72e4c5decf0f7f682cfc725b9f7ea2b336eaba38b3"
KEYCLOAK_NS="keycloak"
KEYCLOAK_DEPLOY="keycloak"
KEYCLOAK_SVC="keycloak"
KEYCLOAK_PORT="8080"
KEYCLOAK_REALM="lab"
# The issuer is the in-cluster URL. KC_HOSTNAME_STRICT=false makes Keycloak take the issuer from the Host header,
# so tokens requested inside the cluster carry exactly this value (checked by e2e.sh).
KEYCLOAK_ISSUER="http://${KEYCLOAK_SVC}.${KEYCLOAK_NS}.svc.cluster.local:${KEYCLOAK_PORT}/realms/${KEYCLOAK_REALM}"
KEYCLOAK_JWKS_URL="${KEYCLOAK_ISSUER}/protocol/openid-connect/certs"
KEYCLOAK_ADMIN_SECRET="keycloak-admin"           # key admin-password (generated once)
KEYCLOAK_CLIENTS_SECRET="keycloak-lab-clients"   # keys lab-agent-secret, lab-guest-secret (generated once)
KEYCLOAK_REALM_SECRET="keycloak-realm-import"    # key lab-realm.json: the rendered realm, which holds the client secrets
LAB_AGENT_CLIENT="lab-agent"                     # client_credentials client with the mcp-user role
LAB_GUEST_CLIENT="lab-guest"                     # client_credentials client WITHOUT the mcp-user role
KEYCLOAK_ROLLOUT_TIMEOUT="600s"

# --- External A2A agent (the "external agent" archetype) --------------------
# The docs demo echo agent (an A2A server outside the lab's control plane). Upstream moving tag :latest
# resolved to this multi-arch index digest (docker buildx imagetools inspect).
A2A_TEST_IMAGE="gcr.io/solo-public/docs/test-a2a-agent:latest@sha256:8417d98c7fe49ca8385c8e2b0f274e0c87f0b71e72ceabd5277d7ea42109700a"
A2A_NS="external"
A2A_DEPLOY="external-echo-agent"
A2A_ROUTE="a2a-external"
A2A_PATH="/a2a-external"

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

# --- Hosted models via OpenRouter (optional; needs OPENROUTER_API_KEY in the environment) -----
# Free-tier OpenRouter models. The API key lives ONLY in a Kubernetes Secret created from the
# OPENROUTER_API_KEY environment variable at run time (never printed, never committed). kagent's
# ModelConfig carries the key via apiKeySecret and calls OpenRouter directly (agentgateway 1.8.1
# backends cannot inject a provider key themselves; newer versions add backend-level auth).
OPENROUTER_KEY_SECRET="openrouter-key"   # namespace kagent, key api-key
OPENROUTER_BASE_URL="https://openrouter.ai/api/v1"
HOSTED_MODEL="meta-llama/llama-3.3-70b-instruct:free"      # serves the hosted kagent agent
HOSTED_MODEL_EXTRA="deepseek/deepseek-chat-v3-0324:free"   # second free model, E2E chat checks only
HOSTED_MODEL_CONFIG="lab-hosted-model"
HOSTED_AGENT="hosted-agent"
HOSTED_ROLLOUT_TIMEOUT="600s"

# ensure_openrouter_secret: create/update the OpenRouter key Secret from the environment. Returns 1
# (without side effects) when OPENROUTER_API_KEY is unset, so callers can skip the hosted tier.
ensure_openrouter_secret() {
  if [[ -z "${OPENROUTER_API_KEY:-}" ]]; then
    return 1
  fi
  kc -n "${KAGENT_NS}" create secret generic "${OPENROUTER_KEY_SECRET}" \
    --from-literal="api-key=${OPENROUTER_API_KEY}" --dry-run=client -o yaml 2>/dev/null \
    | kc apply --server-side --force-conflicts -f - >/dev/null \
    || die "creating Secret ${OPENROUTER_KEY_SECRET} failed"
  log "Secret ${KAGENT_NS}/${OPENROUTER_KEY_SECRET} created/updated from OPENROUTER_API_KEY (value not printed)"
}

# openrouter_key: read the key from the Secret for in-cluster requests (never printed).
openrouter_key() {
  kc -n "${KAGENT_NS}" get secret "${OPENROUTER_KEY_SECRET}" -o jsonpath='{.data.api-key}' | base64 -d
}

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
      -e "s|@A2A_TEST_IMAGE@|${A2A_TEST_IMAGE}|g" \
      -e "s|@OLLAMA_IMAGE@|${OLLAMA_IMAGE}|g" \
      -e "s|@LLM_MODEL@|${LLM_MODEL}|g" \
      -e "s|@HOSTED_MODEL@|${HOSTED_MODEL}|g" \
      -e "s|@OPENROUTER_BASE_URL@|${OPENROUTER_BASE_URL}|g" \
      -e "s|@LLM_GUARD_TRIGGER@|${LLM_GUARD_TRIGGER}|g" \
      -e "s|@LLM_GUARD_MESSAGE@|${LLM_GUARD_MESSAGE}|g" \
      -e "s|@KEYCLOAK_IMAGE@|${KEYCLOAK_IMAGE}|g" \
      -e "s|@KEYCLOAK_ISSUER@|${KEYCLOAK_ISSUER}|g" \
      -e "s|@KEYCLOAK_JWKS_URL@|${KEYCLOAK_JWKS_URL}|g" \
      -e "s|@MCP_AUDIENCE@|${MCP_AUDIENCE}|g" \
      -e "s|@MCP_ROLE@|${MCP_ROLE}|g" \
      -e "s|@LAB_AGENT_CLIENT@|${LAB_AGENT_CLIENT}|g" \
      -e "s|@LAB_GUEST_CLIENT@|${LAB_GUEST_CLIENT}|g" "$1"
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

# ensure_random_secret <namespace> <name> <key>...: create an Opaque Secret with one random 48-hex-character value per
# key, once. Re-runs keep the existing values. Values are generated into variables and never printed or logged.
ensure_random_secret() {
  local ns="$1" name="$2"
  shift 2
  if kc -n "${ns}" get secret "${name}" >/dev/null 2>&1; then
    log "Secret ${name} exists in namespace ${ns}; keeping its values"
    return 0
  fi
  local key value data=""
  for key in "$@"; do
    value="$(openssl rand -hex 24)" || die "could not generate a value for ${name} (is openssl on PATH?)"
    [[ -n "${value}" ]] || die "openssl returned an empty value for ${name}"
    data+="  ${key}: ${value}"$'\n'
  done
  log "Creating Secret ${name} in namespace ${ns} (values not printed)"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ntype: Opaque\nstringData:\n%s' \
    "${name}" "${ns}" "${data}" | kc create -f - >/dev/null || die "creating Secret ${name} failed"
}

# retire_legacy_api_key: delete the API-key policy and Secret of v0.4.0 when they exist (idempotent).
retire_legacy_api_key() {
  log "Removing the retired API-key policy and Secret from ${DEMO_NS} (when present)"
  kc -n "${DEMO_NS}" delete agentgatewaypolicy "${LEGACY_MCP_SECURE_POLICY}" --ignore-not-found >/dev/null
  kc -n "${DEMO_NS}" delete secret "${LEGACY_MCP_SECURE_SECRET}" --ignore-not-found >/dev/null
}

# keycloak_client_secret <key>: print one client secret from the clients Secret (for scripts; never log the output).
keycloak_client_secret() {
  kc -n "${KEYCLOAK_NS}" get secret "${KEYCLOAK_CLIENTS_SECRET}" -o jsonpath="{.data.$1}" | base64 -d
}

# ensure_keycloak_secrets: the admin password and the two client secrets, generated once.
ensure_keycloak_secrets() {
  ensure_random_secret "${KEYCLOAK_NS}" "${KEYCLOAK_ADMIN_SECRET}" admin-password
  ensure_random_secret "${KEYCLOAK_NS}" "${KEYCLOAK_CLIENTS_SECRET}" lab-agent-secret lab-guest-secret
}

# apply_keycloak_realm: render the realm template with the client secrets and store it in the realm Secret.
# Keycloak imports the realm only when it starts (an emptyDir data volume, so a new pod imports again).
apply_keycloak_realm() {
  local agent guest realm
  agent="$(keycloak_client_secret lab-agent-secret)"
  guest="$(keycloak_client_secret lab-guest-secret)"
  [[ -n "${agent}" && -n "${guest}" ]] || die "client secrets are missing from ${KEYCLOAK_CLIENTS_SECRET}"
  realm="$(render "${REPO_ROOT}/manifests/keycloak/lab-realm.template.json")"
  realm="${realm//@LAB_AGENT_SECRET@/${agent}}"
  realm="${realm//@LAB_GUEST_SECRET@/${guest}}"
  local encoded
  encoded="$(printf '%s' "${realm}" | base64 | tr -d '\n')"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ntype: Opaque\ndata:\n  lab-realm.json: %s\n' \
    "${KEYCLOAK_REALM_SECRET}" "${KEYCLOAK_NS}" "${encoded}" | kc apply --server-side --force-conflicts -f - \
    || die "applying Secret ${KEYCLOAK_REALM_SECRET} failed"
}

# apply_keycloak: idempotently apply Keycloak (namespace, Service, Deployment), its Secrets and the realm import.
# Called by up.sh and e2e.sh. Rollout is checked by the caller.
apply_keycloak() {
  apply_manifest manifests/keycloak/keycloak.yaml
  ensure_keycloak_secrets
  apply_keycloak_realm
}

# apply_demo: idempotently apply the demo MCP server, the open /mcp route, and the secured /mcp-secure route
# with its Keycloak JWT, role and rate-limit policies. Retired API-key objects are removed. Called by up.sh and e2e.sh.
apply_demo() {
  apply_manifest manifests/demo/mcp-server.yaml
  apply_manifest manifests/demo/mcp-backend.yaml
  apply_manifest manifests/demo/mcp-secure.yaml
  retire_legacy_api_key
}

# apply_llm_policies: idempotently apply the prompt guard and request limit on the /v1 route (ollama-v1, ns llm).
# Called by up.sh (kagent profile) and by profiles/kagent/e2e.sh. Needs the /v1 route to exist first.
apply_llm_policies() {
  apply_manifest profiles/kagent/manifests/llm-policies.yaml
}

# apply_registry_route: idempotently apply the secured /v0 registry route through the gateway (HTTPRoute
# registry-v0 in the agentregistry namespace, with JWT, role and rate-limit policies). Called by up.sh and
# e2e.sh, so e2e.sh also works on a cluster brought up by an earlier version of up.sh.
apply_registry_route() {
  apply_manifest manifests/registry/registry-route.yaml
}

# apply_external_agent: idempotently apply the external A2A agent (namespace external), its governed
# gateway route and its JWT, role and rate-limit policies. Called by up.sh and e2e.sh.
apply_external_agent() {
  apply_manifest manifests/external/external-agent.yaml
}

# --- Registry-owned deploy-to-runtime ---------------------------------------
# The lab's TWO built images: a minimal A2A v0.3 echo agent (agents/registry-owned/) that conforms to
# what the agentregistry deploy flow generates — Agent Card at /.well-known/agent-card.json on port
# 8080 (the readiness probe the registry injects) and JSON-RPC message/send — and a minimal
# Streamable HTTP MCP server (agents/registry-owned-mcp/, official MCP Python SDK, pinned mcp<2)
# exposing one `echo` tool on port 8000 at /mcp (the transport/path the registry maps onto the kagent
# MCPServer CR's httpTransport). Both are built and pushed to a local OCI registry so the registry's
# generated pods can pull them; the catalog artifacts and the Deployment artifacts are applied through
# the secured /v0 route by the E2E (they need a token).
OWNED_AGENT_DIR="agents/registry-owned"
OWNED_AGENT_IMAGE="localhost:5001/agw-lab/registry-owned-agent:v0.2.0"
OWNED_MCP_DIR="agents/registry-owned-mcp"
OWNED_MCP_IMAGE="localhost:5001/agw-lab/registry-owned-mcp:v0.2.1"
LOCAL_REGISTRY_CONTAINER="kind-registry"
LOCAL_REGISTRY_PORT="5001"

# ensure_local_registry: run a local OCI registry (registry:2) on the kind docker network, publish it
# on the host at 127.0.0.1:${LOCAL_REGISTRY_PORT}, and make the node's containerd resolve image
# references like localhost:${LOCAL_REGISTRY_PORT}/<repo> to it (idempotent config append, from
# scripts/kind-registry-patch.toml, followed by a containerd restart). Docker is required.
ensure_local_registry() {
  local node
  node="$(kubectl --context "${KUBE_CONTEXT}" get nodes -o jsonpath='{.items[0].metadata.name}')"
  if ! docker inspect "${LOCAL_REGISTRY_CONTAINER}" >/dev/null 2>&1; then
    log "Starting the local registry container ${LOCAL_REGISTRY_CONTAINER} (host port ${LOCAL_REGISTRY_PORT})"
    docker run -d --restart=always --name "${LOCAL_REGISTRY_CONTAINER}" \
      -p "127.0.0.1:${LOCAL_REGISTRY_PORT}:5000" registry:2 >/dev/null \
      || die "starting the local registry container failed"
  fi
  docker network connect kind "${LOCAL_REGISTRY_CONTAINER}" >/dev/null 2>&1 || true
  if ! docker exec "${node}" grep -q "${LOCAL_REGISTRY_PORT}" /etc/containerd/config.toml 2>/dev/null; then
    log "Patching the node's containerd with the local-registry mirror and restarting containerd"
    docker cp "$(native_path "${REPO_ROOT}/scripts/kind-registry-patch.toml")" "${node}:/root/kind-registry-patch.toml" \
      || die "copying the containerd registry patch to the node failed"
    docker exec "${node}" sh -c \
      "cat /root/kind-registry-patch.toml >> /etc/containerd/config.toml && systemctl restart containerd" \
      || die "patching the node's containerd failed"
    poll 120 "node Ready after the containerd restart" \
      bash -c "kubectl --context ${KUBE_CONTEXT} wait --for=condition=Ready node ${node} --timeout=5s"
  fi
}

# build_push_owned_agent: build the lab's demo agent image and push it to the local registry.
# Cached layers make re-runs fast.
build_push_owned_agent() {
  log "Building and pushing ${OWNED_AGENT_IMAGE} (the lab's one built image)"
  docker build -t "${OWNED_AGENT_IMAGE}" "$(native_path "${REPO_ROOT}/${OWNED_AGENT_DIR}")" >/dev/null \
    || die "building ${OWNED_AGENT_DIR} failed"
  docker push "${OWNED_AGENT_IMAGE}" >/dev/null \
    || die "pushing ${OWNED_AGENT_IMAGE} to the local registry failed"
}

# build_push_owned_mcp: build the lab's demo MCP server image and push it to the local registry.
build_push_owned_mcp() {
  log "Building and pushing ${OWNED_MCP_IMAGE} (the lab's second built image)"
  docker build -t "${OWNED_MCP_IMAGE}" "$(native_path "${REPO_ROOT}/${OWNED_MCP_DIR}")" >/dev/null \
    || die "building ${OWNED_MCP_DIR} failed"
  docker push "${OWNED_MCP_IMAGE}" >/dev/null \
    || die "pushing ${OWNED_MCP_IMAGE} to the local registry failed"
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
