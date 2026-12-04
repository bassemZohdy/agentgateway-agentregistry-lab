#!/usr/bin/env bash
# Demo fleet: a random number (FLEET_MIN..FLEET_MAX) of instances of each artifact type — MCP servers,
# agents and skills — served through agentgateway and registered in agentregistry.
# Sourced by scripts/up.sh, scripts/e2e.sh and profiles/kagent/e2e.sh; never executed directly.
#
# What each instance is:
#   MCP    mcp-fleet-<i>     Deployment + Service (the demo fetcher image, namespace demo), an
#                            AgentgatewayBackend + HTTPRoute /mcp-fleet-<i> on the gateway, and a
#                            catalog entry gateway-fetch-mcp-<i> registered through the secured /v0
#                            route (registration happens in the E2E, which holds a token).
#                            Part of the CORE profile: no kagent needed.
#   AGENT  fleet-agent-<i>   a declarative kagent Agent (namespace kagent, model lab-model) whose only
#                            tool is the RemoteMCPServer fleet-mcp-<i>, pointing at gateway
#                            /mcp-fleet-<i>. The 0.5B model is a smoke test: the E2E checks readiness,
#                            not tool calling (see README "Model choice").
#                            KAGENT PROFILE ONLY: applied after install_kagent, checked in the
#                            kagent E2E (the fleet agents are the "kagent side" of the fleet).
#   SKILL  fleet-skill-<i>   a metadata-only catalog Skill entry (metadata + title/description).
#                            Skills are referenced artifacts (git sources or scaffolded skill.yaml),
#                            not runtime objects; the registry scaffold publishes exactly this shape.
#                            Part of the CORE profile (catalog registration only).
#   PROMPT fleet-prompt-<i>  a catalog Prompt entry (spec.content + description, the shape the arctl
#                            prompt scaffold publishes). Part of the CORE profile (catalog only).
#
# Registry `Agent` artifacts are deliberately NOT registered for the fleet agents: the fleet agents
# are kagent CRs (platform-owned), and a *deployable* catalog Agent needs a built OCI image or git
# source, which the lab does not build. A source-less catalog Agent record (metadata only, as the
# external agent demonstrates) is possible but not deployable — see README "Agent archetypes".
#
# The counts are chosen randomly once and persisted in ConfigMap fleet-counts (namespace demo), so
# re-runs of up.sh/e2e.sh reconcile to the same fleet instead of drifting to new random sizes.

FLEET_MIN=2
FLEET_MAX=5
FLEET_COUNTS_CONFIGMAP="fleet-counts"   # namespace demo; holds keys mcps, agents, skills, prompts

# ensure_fleet_counts: read the persisted fleet sizes, or pick them randomly once and store them.
# Sets FLEET_MCP, FLEET_AGENTS, FLEET_SKILLS and FLEET_PROMPTS (each in FLEET_MIN..FLEET_MAX).
# A ConfigMap from before prompts joined the fleet has no prompts key; it is patched once.
ensure_fleet_counts() {
  local range=$((FLEET_MAX - FLEET_MIN + 1)) cm="${FLEET_COUNTS_CONFIGMAP}"
  if kc -n "${DEMO_NS}" get configmap "${cm}" >/dev/null 2>&1; then
    FLEET_MCP="$(kc -n "${DEMO_NS}" get configmap "${cm}" -o jsonpath='{.data.mcps}')"
    FLEET_AGENTS="$(kc -n "${DEMO_NS}" get configmap "${cm}" -o jsonpath='{.data.agents}')"
    FLEET_SKILLS="$(kc -n "${DEMO_NS}" get configmap "${cm}" -o jsonpath='{.data.skills}')"
    FLEET_PROMPTS="$(kc -n "${DEMO_NS}" get configmap "${cm}" -o jsonpath='{.data.prompts}')"
    if [[ -z "${FLEET_PROMPTS}" ]]; then
      FLEET_PROMPTS=$(( (RANDOM % range) + FLEET_MIN ))
      kc -n "${DEMO_NS}" patch configmap "${cm}" -p "{\"data\":{\"prompts\":\"${FLEET_PROMPTS}\"}}" >/dev/null \
        || die "patching ConfigMap ${cm} with the prompts count failed"
      log "ConfigMap ${cm} had no prompts key (older fleet); added prompts=${FLEET_PROMPTS}"
    fi
    log "Fleet counts already chosen: ${FLEET_MCP} MCP servers, ${FLEET_AGENTS} agents, ${FLEET_SKILLS} skills, ${FLEET_PROMPTS} prompts"
  else
    FLEET_MCP=$(( (RANDOM % range) + FLEET_MIN ))
    FLEET_AGENTS=$(( (RANDOM % range) + FLEET_MIN ))
    FLEET_SKILLS=$(( (RANDOM % range) + FLEET_MIN ))
    FLEET_PROMPTS=$(( (RANDOM % range) + FLEET_MIN ))
    log "Chosen fleet counts: ${FLEET_MCP} MCP servers, ${FLEET_AGENTS} agents, ${FLEET_SKILLS} skills, ${FLEET_PROMPTS} prompts"
    kc -n "${DEMO_NS}" create configmap "${cm}" \
      --from-literal="mcps=${FLEET_MCP}" --from-literal="agents=${FLEET_AGENTS}" \
      --from-literal="skills=${FLEET_SKILLS}" --from-literal="prompts=${FLEET_PROMPTS}" >/dev/null \
      || die "creating ConfigMap ${cm} failed"
  fi
  for v in FLEET_MCP FLEET_AGENTS FLEET_SKILLS FLEET_PROMPTS; do
    local n="${!v}"
    [[ "${n}" =~ ^[0-9]+$ && n -ge FLEET_MIN && n -le FLEET_MAX ]] \
      || die "${v}=${n} is outside ${FLEET_MIN}..${FLEET_MAX}"
  done
}

# fleet_mcp_yaml <i>: the manifests of fleet MCP server instance <i> (Deployment, Service, backend, route).
fleet_mcp_yaml() {
  local i="$1"
  cat <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mcp-fleet-${i}
  namespace: ${DEMO_NS}
  labels:
    app.kubernetes.io/managed-by: agw-registry-fleet
spec:
  selector:
    matchLabels:
      app: mcp-fleet-${i}
  template:
    metadata:
      labels:
        app: mcp-fleet-${i}
    spec:
      containers:
        - name: mcp-fleet-${i}
          image: ${DEMO_MCP_IMAGE}
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 8000
              name: http
---
apiVersion: v1
kind: Service
metadata:
  name: mcp-fleet-${i}
  namespace: ${DEMO_NS}
  labels:
    app: mcp-fleet-${i}
spec:
  selector:
    app: mcp-fleet-${i}
  ports:
    - name: http
      port: 80
      targetPort: 8000
      appProtocol: agentgateway.dev/mcp
---
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: mcp-fleet-${i}
  namespace: ${DEMO_NS}
spec:
  mcp:
    targets:
      - name: mcp-fleet-target-${i}
        static:
          backendRef:
            name: mcp-fleet-${i}
          port: 80
          protocol: SSE
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: mcp-fleet-${i}
  namespace: ${DEMO_NS}
spec:
  parentRefs:
    - name: agentgateway-proxy
      namespace: ${AGW_NS}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /mcp-fleet-${i}
      backendRefs:
        - name: mcp-fleet-${i}
          group: agentgateway.dev
          kind: AgentgatewayBackend
EOF
}

# fleet_agent_yaml <i>: the kagent resources of fleet agent instance <i> (RemoteMCPServer + Agent).
fleet_agent_yaml() {
  local i="$1"
  cat <<EOF
---
apiVersion: kagent.dev/v1alpha2
kind: RemoteMCPServer
metadata:
  name: fleet-mcp-${i}
  namespace: ${KAGENT_NS}
spec:
  description: Fleet MCP server ${i} (website fetcher, through agentgateway)
  protocol: STREAMABLE_HTTP
  url: http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local/mcp-fleet-${i}
  timeout: 30s
---
apiVersion: kagent.dev/v1alpha2
kind: Agent
metadata:
  name: fleet-agent-${i}
  namespace: ${KAGENT_NS}
spec:
  description: Fleet agent ${i}; fetches web pages through the gateway MCP server
  type: Declarative
  declarative:
    modelConfig: ${KAGENT_MODEL_CONFIG}
    systemMessage: |-
      You are a concise assistant. Answer in one or two short sentences.
      When the user asks for a web page, use the fetch tool.
    tools:
      - type: McpServer
        mcpServer:
          apiGroup: kagent.dev
          kind: RemoteMCPServer
          name: fleet-mcp-${i}
          toolNames:
            - fetch
EOF
}

# fleet_mcp_entry_yaml <i>: the agentregistry catalog entry of fleet MCP server <i>.
# Applied through the secured /v0 route by the E2E (same shape as manifests/demo/registry-entry.yaml).
fleet_mcp_entry_yaml() {
  local i="$1"
  cat <<EOF
apiVersion: ar.dev/v1alpha1
kind: MCPServer
metadata:
  name: gateway-fetch-mcp-${i}
spec:
  description: Fleet website fetcher MCP server ${i}, served through agentgateway
  remote:
    type: streamable-http
    url: http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local/mcp-fleet-${i}
EOF
}

# fleet_skill_yaml <i>: the agentregistry catalog entry of fleet skill <i> (metadata-only, the same
# shape the arctl skill scaffold publishes).
fleet_skill_yaml() {
  local i="$1"
  cat <<EOF
apiVersion: ar.dev/v1alpha1
kind: Skill
metadata:
  name: fleet-skill-${i}
spec:
  title: Fleet skill ${i}
  description: Demo skill ${i} registered by the agw-registry lab fleet
EOF
}

# fleet_prompt_yaml <i>: the agentregistry catalog entry of fleet prompt <i> (content + description,
# the same shape the arctl prompt scaffold publishes).
fleet_prompt_yaml() {
  local i="$1"
  cat <<EOF
apiVersion: ar.dev/v1alpha1
kind: Prompt
metadata:
  name: fleet-prompt-${i}
spec:
  description: Demo system prompt ${i} registered by the agw-registry lab fleet
  content: |-
    You are fleet prompt ${i}, a concise demo assistant registered in agentregistry.
    Answer in one short sentence.
EOF
}

# apply_fleet_mcps: pick (or reuse) the counts, then apply every fleet MCP instance and wait for its
# rollout. Part of the core profile. Idempotent. Catalog registration and the checks live in the E2E
# (it holds the Keycloak token).
apply_fleet_mcps() {
  ensure_fleet_counts
  local i
  for ((i = 1; i <= FLEET_MCP; i++)); do
    fleet_mcp_yaml "${i}" | kc apply --server-side --force-conflicts -f - >/dev/null
    rollout_ok "${DEMO_NS}" "mcp-fleet-${i}"
  done
  log "Fleet: ${FLEET_MCP} MCP server(s) applied in ${DEMO_NS}"
}

# apply_fleet_agents: apply every fleet agent (and its RemoteMCPServer) and wait for the rollouts.
# Needs install_kagent first (the ModelConfig and the kagent namespace). Kagent profile only. Idempotent.
apply_fleet_agents() {
  ensure_fleet_counts
  local i
  for ((i = 1; i <= FLEET_AGENTS; i++)); do
    fleet_agent_yaml "${i}" | kc apply --server-side --force-conflicts -f - >/dev/null
    rollout_ok "${KAGENT_NS}" "fleet-agent-${i}" "${KAGENT_ROLLOUT_TIMEOUT}"
  done
  log "Fleet: ${FLEET_AGENTS} agent(s) applied in ${KAGENT_NS}"
}
