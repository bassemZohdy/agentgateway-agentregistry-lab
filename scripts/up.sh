#!/usr/bin/env bash
# Create (or reuse) the Kind cluster and install the stack. Idempotent: safe to re-run.
# Usage: scripts/up.sh [core|kagent]   (default: core; kagent is a superset of core)
set -euo pipefail
export MSYS_NO_PATHCONV=1
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# Demo fleet: MCP servers (core) and agents (kagent profile); sourced for apply_fleet_*.
# shellcheck source=fleet.sh
source "$(dirname "${BASH_SOURCE[0]}")/fleet.sh"

# check_memory: warn when Docker has less memory than the kagent profile needs.
check_memory() {
  local bytes gib
  bytes="$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
  gib=$((bytes / 1024 / 1024 / 1024))
  if (( gib < 6 )); then
    log "WARNING: Docker reports ${gib} GiB of memory; the kagent profile needs about 6 GiB"
  fi
}

# create_cluster: create the Kind cluster unless it already exists.
create_cluster() {
  if cluster_exists; then
    log "Kind cluster ${CLUSTER_NAME} already exists; reusing it"
  else
    log "Creating Kind cluster ${CLUSTER_NAME}"
    kind create cluster --name "${CLUSTER_NAME}" --config "$(native_path "${REPO_ROOT}/kind/cluster.yaml")" \
      --image "${KIND_NODE_IMAGE}" || die "kind create cluster failed"
  fi
  poll 120 "node Ready" bash -c "kubectl --context ${KUBE_CONTEXT} wait --for=condition=Ready node --all --timeout=5s"
}

# install_gateway_api: install the standard Gateway API CRDs (server-side apply is idempotent).
install_gateway_api() {
  log "Installing Gateway API CRDs ${GATEWAY_API_VERSION}"
  kc apply --server-side --force-conflicts -f "${GATEWAY_API_CRDS_URL}" || die "Gateway API CRD install failed"
}

# install_agentgateway: install the agentgateway CRDs and controller, then wait for the controller.
install_agentgateway() {
  log "Installing agentgateway CRDs ${AGW_CHART_VERSION}"
  hc upgrade -i agentgateway-crds "${AGW_CRDS_CHART}" --create-namespace -n "${AGW_NS}" \
    --version "${AGW_CHART_VERSION}" || die "agentgateway-crds install failed"
  log "Installing agentgateway controller ${AGW_CHART_VERSION}"
  hc upgrade -i agentgateway "${AGW_CHART}" -n "${AGW_NS}" \
    --version "${AGW_CHART_VERSION}" || die "agentgateway install failed"
  rollout_ok "${AGW_NS}" "${AGW_CONTROLLER_DEPLOY}"
}

# apply_gateway: apply the Gateway, then wait for the proxy Deployment to exist and roll out.
# The Gateway address is not awaited: the Service is ClusterIP, so there is no external address.
apply_gateway() {
  log "Applying manifests/gateway.yaml"
  apply_manifest manifests/gateway.yaml
  poll 120 "deployment/${AGW_PROXY_DEPLOY} to exist" kc -n "${AGW_NS}" get "deployment/${AGW_PROXY_DEPLOY}"
  rollout_ok "${AGW_NS}" "${AGW_PROXY_DEPLOY}"
}

# install_agentregistry: install the registry chart with its bundled PostgreSQL, then wait for both pods.
install_agentregistry() {
  log "Installing agentregistry ${AR_CHART_VERSION}"
  hc upgrade -i agentregistry "${AR_CHART}" -n "${AR_NS}" --create-namespace \
    --version "${AR_CHART_VERSION}" -f "$(native_path "${REPO_ROOT}/helm/agentregistry-values.yaml")" \
    || die "agentregistry install failed"
  rollout_ok "${AR_NS}" "${AR_DEPLOY}"
  rollout_ok "${AR_NS}" "${AR_PG_DEPLOY}"
  log "Applying the secured /v0 registry route through the gateway"
  apply_registry_route
  log "Applying the external A2A agent (namespace external, governed gateway route)"
  apply_external_agent
}

# install_keycloak: deploy Keycloak in dev mode (realm imported at start), the OIDC issuer for /mcp-secure.
install_keycloak() {
  log "Installing Keycloak (OIDC provider for /mcp-secure, dev mode; the first start pulls the image)"
  apply_keycloak
  rollout_ok "${KEYCLOAK_NS}" "${KEYCLOAK_DEPLOY}" "${KEYCLOAK_ROLLOUT_TIMEOUT}"
}

# install_demo: apply the demo MCP server, the /mcp and /mcp-secure routes, and the JWT, role and rate-limit policies.
install_demo() {
  log "Applying demo MCP server, routes and MCP policies (Keycloak secrets are created only once)"
  apply_demo
}

# install_llm: create the model-fleet ConfigMap first (the Ollama pod reads it at start), deploy
# Ollama with the fleet, then route /v1 and /api through agentgateway-proxy, and add one route per
# fleet model under /models/.
install_llm() {
  apply_model_fleet_config
  log "Deploying Ollama with the model fleet (first start pulls every model; this can take minutes)"
  apply_manifest profiles/kagent/manifests/ollama.yaml
  rollout_ok "${LLM_NS}" "${OLLAMA_DEPLOY}" "${LLM_ROLLOUT_TIMEOUT}"
  log "Routing LLM traffic through agentgateway"
  apply_manifest profiles/kagent/manifests/llm-route.yaml
  log "Applying LLM policies on /v1 (prompt guard and request limit; /api is not limited)"
  apply_llm_policies
  apply_model_fleet_routes
}

# install_kagent: install kagent 0.10.x with Ollama as the default provider through the gateway.
install_kagent() {
  log "Installing kagent CRDs ${KAGENT_CHART_VERSION}"
  hc upgrade -i kagent-crds "${KAGENT_CRDS_CHART}" --create-namespace -n "${KAGENT_NS}" \
    --version "${KAGENT_CHART_VERSION}" || die "kagent-crds install failed"
  log "Installing kagent ${KAGENT_CHART_VERSION}"
  hc upgrade -i kagent "${KAGENT_CHART}" -n "${KAGENT_NS}" --version "${KAGENT_CHART_VERSION}" \
    -f "$(native_path "${REPO_ROOT}/profiles/kagent/helm/kagent-values.yaml")" \
    --set "providers.ollama.model=${LLM_MODEL}" || die "kagent install failed"
  rollout_ok "${KAGENT_NS}" "${KAGENT_CONTROLLER_DEPLOY}" "${KAGENT_ROLLOUT_TIMEOUT}"
  rollout_ok "${KAGENT_NS}" "${KAGENT_UI_DEPLOY}" "${KAGENT_ROLLOUT_TIMEOUT}"
  rollout_ok "${KAGENT_NS}" "${KAGENT_PG_DEPLOY}" "${KAGENT_ROLLOUT_TIMEOUT}"
  log "Applying kagent resources (ModelConfig, RemoteMCPServer, Agent)"
  apply_manifest profiles/kagent/manifests/kagent-resources.yaml
  rollout_ok "${KAGENT_NS}" "${KAGENT_AGENT}" "${KAGENT_ROLLOUT_TIMEOUT}"
}

# install_deploy_runtime: host-side preparation for the registry-owned deploy-to-runtime scenario —
# the local OCI registry (with the node's containerd mirror) and the lab's one built image. The
# catalog Agent and Deployment artifacts are applied through the secured /v0 route by the E2E.
install_deploy_runtime() {
  log "Preparing the local registry and the registry-owned agent and MCP server images"
  ensure_local_registry
  build_push_owned_agent
  build_push_owned_mcp
}

# install_hosted_models: the optional hosted tier (OpenRouter free models). Skipped with a log when
# OPENROUTER_API_KEY is not set in the environment. Applies the hosted ModelConfig and demo agent
# (the API key flows from the environment into a Kubernetes Secret; nothing is printed or committed).
install_hosted_models() {
  if [[ -z "${OPENROUTER_API_KEY:-}" ]]; then
    log "OPENROUTER_API_KEY is not set; hosted models skipped (the lab works without any API key)"
    return 0
  fi
  log "Applying the hosted model tier (OpenRouter free models; key from the environment into a Secret)"
  ensure_openrouter_secret
  apply_manifest profiles/kagent/manifests/hosted-model.yaml
  rollout_ok "${KAGENT_NS}" "${HOSTED_AGENT}" "${HOSTED_ROLLOUT_TIMEOUT}"
}

# summary: print the endpoints a user needs next.
summary() {
  log "Cluster ${CLUSTER_NAME} is ready (context ${KUBE_CONTEXT}, profile ${PROFILE})"
  kc get svc -n "${AGW_NS}" "${AGW_PROXY_SVC}" -o wide
  kc get svc -n "${AR_NS}" "${AR_SVC}" -o wide
  log "Next: scripts/e2e.sh ${PROFILE}"
}

main() {
  PROFILE="$(parse_profile "${1:-core}")"
  check_memory
  create_cluster
  install_gateway_api
  install_agentgateway
  apply_gateway
  install_agentregistry
  install_keycloak
  install_demo
  log "Applying the demo fleet MCP servers (random counts, persisted once in a ConfigMap)"
  apply_fleet_mcps
  if [[ "${PROFILE}" == "kagent" ]]; then
    install_llm
    install_kagent
    install_deploy_runtime
    install_hosted_models
    log "Applying the demo fleet agents (the kagent side of the fleet)"
    apply_fleet_agents
  fi
  summary
}

main "$@"
