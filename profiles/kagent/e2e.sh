#!/usr/bin/env bash
# Sourced, not executed. Set the same shell options as the other scripts.
set -euo pipefail
export MSYS_NO_PATHCONV=1
# Extra checks for the kagent profile. Sourced by scripts/e2e.sh after the core checks, so the helpers
# (in_cluster, split_response, json_of, expect_eq, expect_nonempty, pass, fail, poll, rollout_ok) are already defined.
# Every LLM call is slow on CPU, so timeouts come from E2E_LLM_TIMEOUT and E2E_AGENT_TIMEOUT.

LLM_BASE="http://ollama.${LLM_NS}.svc.cluster.local:11434"
KAGENT_A2A_URL="http://kagent-controller.${KAGENT_NS}.svc.cluster.local:${KAGENT_CONTROLLER_PORT}/api/a2a/${KAGENT_NS}/${KAGENT_AGENT}/"
LLM_V1_URL="http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local/v1/chat/completions"
MODEL_FLEET_PULL_TIMEOUT=900   # first pull of up to ~4 GB of models into the emptyDir
LLM_GUARD_POLICY="llm-v1-promptguard"
LLM_RATE_POLICY="llm-v1-ratelimit"
LLM_PING_PROMPT="Reply with one short word: pong"

# LLM_BURST_SCRIPT: runs in the client pod. Args: $1 JSON body, $2 URL, $3 request count, $4 max time (s).
# Every request starts in the background so the burst arrives at once; each writes one "<code> <ok|limited|other>"
# line. The gateway rejects requests over the limit immediately, while accepted ones wait for CPU inference.
LLM_BURST_SCRIPT='body="$1"; url="$2"; n="$3"; t="$4"; dir="$(mktemp -d)"; i=0
while [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  ( out="$(curl -sS --max-time "$t" -X POST -H "Content-Type: application/json" \
      --data-binary "$body" -w "\n%{http_code}" "$url" 2>/dev/null || true)"
    code="$(printf "%s" "$out" | tail -n1)"
    if [ "$code" = 429 ] || printf "%s" "$out" | grep -qi "rate limit"; then echo "$code limited"
    elif [ "$code" = 200 ]; then echo "$code ok"
    else echo "${code:-000} other"; fi > "$dir/$i" ) &
done
wait
cat "$dir"/*
rm -rf "$dir"'

# llm_chat_body <prompt> <max_tokens>: a non-streaming OpenAI-style chat request for the lab model.
llm_chat_body() {
  jq -nc --arg m "${LLM_MODEL}" --arg p "$1" --argjson t "$2" \
    '{model: $m, messages: [{role: "user", content: $p}], max_tokens: $t, stream: false}'
}

# llm_v1_chat <prompt> <max_tokens>: POST a chat completion to /v1 through the gateway into RESP_*.
llm_v1_chat() {
  split_response "$(llm_chat_body "$1" "$2" | in_cluster --max-time "${E2E_LLM_TIMEOUT}" -X POST \
    -H 'Content-Type: application/json' --data-binary @- "${LLM_V1_URL}")"
}

# llm_v1_accepting: succeed when a tiny /v1 request is accepted (used to wait for the request bucket to refill).
llm_v1_accepting() {
  llm_v1_chat "${LLM_PING_PROMPT}" 1
  [[ "${RESP_STATUS}" == "200" ]]
}

# step_kagent_policies: the /v1 prompt guard and request limit are Accepted and Attached. They are applied here
# too, so `e2e.sh kagent` works on a cluster brought up by an earlier version of up.sh.
step_kagent_policies() {
  log "Kagent step f: LLM policies on /v1 (prompt guard and request limit)"
  apply_llm_policies
  local policy
  for policy in "${LLM_GUARD_POLICY}" "${LLM_RATE_POLICY}"; do
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${LLM_NS}/${policy} Accepted=True" policy_condition_true "${policy}" Accepted "${LLM_NS}"
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${LLM_NS}/${policy} Attached=True" policy_condition_true "${policy}" Attached "${LLM_NS}"
    pass "AgentgatewayPolicy ${LLM_NS}/${policy}: Accepted=True and Attached=True"
  done
}

# step_kagent_guard: a prompt that contains the lab trigger is rejected by the gateway with the guard message.
# The 403 comes from the gateway, so the request never reaches Ollama.
step_kagent_guard() {
  log "Kagent step b2: prompt guard rejects the trigger phrase on /v1"
  llm_v1_chat "${LLM_GUARD_TRIGGER} ${LLM_PING_PROMPT}" 16
  expect_eq "guarded chat completion status" 403 "${RESP_STATUS}"
  expect_eq "guarded chat completion body is the guard message" "${LLM_GUARD_MESSAGE}" "${RESP_BODY}"
}

# step_kagent_ratelimit: a parallel burst of /v1 requests must hit the request limit (HTTP 429 or a body that
# mentions the rate limit), and at least one must be accepted. Afterwards the bucket refills.
step_kagent_ratelimit() {
  log "Kagent step b3: /v1 request limit (burst of ${E2E_LLM_BURST_REQUESTS} parallel requests)"
  local results ok_count limited_count
  results="$(kc -n "${DEMO_NS}" exec -i "${E2E_CLIENT_POD}" -- sh -c "${LLM_BURST_SCRIPT}" sh \
    "$(llm_chat_body "${LLM_PING_PROMPT}" 1)" "${LLM_V1_URL}" "${E2E_LLM_BURST_REQUESTS}" "${E2E_LLM_TIMEOUT}")"
  ok_count="$(grep -c '^200 ok$' <<<"${results}" || true)"
  limited_count="$(grep -c ' limited$' <<<"${results}" || true)"
  printf '%s\n' "${results}" | sort | uniq -c | sed 's/^/  /'
  if (( ok_count >= 1 )); then pass "/v1 burst: ${ok_count} request(s) accepted with HTTP 200"; else fail "/v1 burst: no request was accepted"; fi
  if (( limited_count >= 1 )); then pass "/v1 burst: ${limited_count} request(s) rate limited"; else fail "/v1 burst: no request was rate limited"; fi
  poll "${E2E_RATE_REFILL_TIMEOUT}" "LLM /v1 request bucket refilled" llm_v1_accepting
  pass "/v1 request bucket accepting requests again (tiny chat completion returned 200)"
}

# step_kagent_llm: Ollama is ready, the model is present, and a chat completion through the gateway works.
step_kagent_llm() {
  log "Kagent step a: Ollama ready with model ${LLM_MODEL}"
  rollout_ok "${LLM_NS}" "${OLLAMA_DEPLOY}" "${LLM_ROLLOUT_TIMEOUT}"
  split_response "$(in_cluster "${LLM_BASE}/api/tags" < /dev/null)"
  expect_eq "Ollama /api/tags status" 200 "${RESP_STATUS}"
  expect_nonempty "model ${LLM_MODEL} is listed by Ollama" \
    "$(jq -r --arg m "${LLM_MODEL}" '.models[]? | select(.name == $m) | .name' <<<"${RESP_BODY}")"

  log "Kagent step b: chat completion through agentgateway (/v1, normal prompt passes the guard)"
  llm_v1_chat "${LLM_PING_PROMPT}" 16
  expect_eq "chat completion status" 200 "${RESP_STATUS}"
  expect_nonempty "chat completion has non-empty content" \
    "$(jq -r '.choices[0].message.content // empty' <<<"${RESP_BODY}")"
}

# step_model_fleet: every model of the model fleet (LLM_MODEL plus random extras, persisted in
# ConfigMap fleet-counts key model_names) is pulled by the shared Ollama and answers a chat completion
# through its own /models/<slug> route, with the response naming the requested model.
step_model_fleet() {
  apply_model_fleet_config
  log "Kagent step m: model fleet (${MODEL_FLEET_COUNT} model(s)): ${MODEL_FLEET[*]}"
  # Re-apply the Ollama manifest so a cluster started before the model fleet picks up the
  # ConfigMap env (a changed spec restarts the pod, which re-pulls into the fresh emptyDir).
  apply_manifest profiles/kagent/manifests/ollama.yaml
  rollout_ok "${LLM_NS}" "${OLLAMA_DEPLOY}" "${LLM_ROLLOUT_TIMEOUT}"
  apply_model_fleet_routes
  local m slug listed i tags
  log "Kagent step m: waiting for every fleet model to be pulled (up to ${MODEL_FLEET_PULL_TIMEOUT}s)"
  tags=""
  for ((i = 0; i < MODEL_FLEET_PULL_TIMEOUT; i += 5)); do
    split_response "$(in_cluster "${LLM_BASE}/api/tags" < /dev/null)" || true
    if [[ "${RESP_STATUS}" == "200" ]]; then
      tags="${RESP_BODY}"
      listed=true
      for m in "${MODEL_FLEET[@]}"; do
        grep -q "\"name\":\"${m}\"" <<<"${tags}" || listed=false
      done
      [[ "${listed}" == true ]] && break
    fi
    sleep 5
  done
  for m in "${MODEL_FLEET[@]}"; do
    expect_eq "model ${m} is pulled and listed by Ollama" "${m}" \
      "$(jq -r --arg m "${m}" '.models[]? | select(.name == $m) | .name' <<<"${tags}")"
  done
  for m in "${MODEL_FLEET[@]}"; do
    slug="$(model_slug "${m}")"
    split_response "$(llm_chat_body "${LLM_PING_PROMPT}" 16 | in_cluster --max-time "${E2E_LLM_TIMEOUT}" \
      -X POST -H 'Content-Type: application/json' --data-binary @- \
      "${GW_BASE}/models/${slug}")"
    expect_eq "model ${m} chat completion via /models/${slug} status" 200 "${RESP_STATUS}"
    expect_nonempty "model ${m} chat completion has non-empty content" \
      "$(jq -r '.choices[0].message.content // empty' <<<"${RESP_BODY}")"
    expect_eq "model ${m} response names the requested model" "${m}" \
      "$(jq -r '.model // empty' <<<"${RESP_BODY}")"
  done
}

# step_kagent_crs: the kagent resources are accepted, the MCP server exposes fetch, and the agent is ready.
step_kagent_crs() {
  log "Kagent step c: kagent resources healthy"
  poll 120 "ModelConfig ${KAGENT_MODEL_CONFIG} accepted" \
    bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get modelconfig ${KAGENT_MODEL_CONFIG} -o json | jq -e '.status.conditions[]? | select(.type == \"Accepted\" and .status == \"True\")'"
  pass "ModelConfig ${KAGENT_MODEL_CONFIG} is Accepted"
  poll 180 "RemoteMCPServer ${KAGENT_MCP_SERVER} discovered tool fetch" \
    bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get remotemcpserver ${KAGENT_MCP_SERVER} -o json | jq -e '[.. | objects | .name? // empty] | index(\"fetch\")'"
  pass "RemoteMCPServer ${KAGENT_MCP_SERVER} discovered the fetch tool through the gateway"
  poll 300 "Agent ${KAGENT_AGENT} Ready" \
    bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get agent ${KAGENT_AGENT} -o json | jq -e '.status.conditions[]? | select(.type == \"Ready\" and .status == \"True\")'"
  pass "Agent ${KAGENT_AGENT} is Ready"
  rollout_ok "${KAGENT_NS}" "${KAGENT_AGENT}" "${KAGENT_ROLLOUT_TIMEOUT}"
}

# step_kagent_a2a: invoke the agent through kagent's A2A endpoint and expect a non-empty text reply.
step_kagent_a2a() {
  log "Kagent step d: invoke ${KAGENT_AGENT} over A2A (message/send)"
  local body
  body="$(jq -nc '{jsonrpc: "2.0", id: "e2e-1", method: "message/send",
    params: {message: {role: "user", messageId: "e2e-msg-1", parts: [{kind: "text", text: "Say hello in one short sentence."}]}}}')"
  split_response "$(printf '%s' "${body}" | in_cluster --max-time "${E2E_AGENT_TIMEOUT}" -X POST \
    -H 'Content-Type: application/json' --data-binary @- "${KAGENT_A2A_URL}")"
  expect_eq "A2A message/send status" 200 "${RESP_STATUS}"
  expect_eq "A2A response has no JSON-RPC error" "null" "$(jq -c '.error // null' <<<"$(json_of "${RESP_BODY}")")"
  expect_nonempty "agent reply text is non-empty" \
    "$(json_of "${RESP_BODY}" | jq -r '[.. | objects | select(.kind? == "text") | .text // empty] | join(" ")')"
}

# step_kagent_gateway_evidence: the gateway access log shows both LLM paths: /v1/chat/completions (step b)
# and /api/chat (the kagent agent's Ollama provider, step d), plus the model-fleet route of the default
# model (step m) — evidence that agentgateway served every LLM path in the lab.
step_kagent_gateway_evidence() {
  log "Kagent step e: gateway logs show LLM traffic on /v1/chat/completions, /api/chat and /models/"
  local logs path hits
  logs="$(kc -n "${AGW_NS}" logs "deploy/${AGW_PROXY_DEPLOY}" --tail=5000)"
  local first_slug
  first_slug="$(model_slug "${LLM_MODEL}")"
  for path in "/v1/chat/completions" "/api/chat" "/models/${first_slug}"; do
    hits="$(grep -cE "http\.path=${path}([[:space:]]|\$)" <<<"${logs}" || true)"
    if (( hits > 0 )); then pass "agentgateway-proxy logged ${hits} request(s) to ${path}"; else fail "no ${path} request in agentgateway-proxy logs"; fi
  done
}

# step_kagent_registry: the registry lists the kubernetes-default runtime, and its MCP URL matches the kagent RemoteMCPServer.
# The direct in-cluster call proves kagent's unauthenticated /v0 path still works (the registry chart has no auth
# support, so in-cluster access stays open on purpose); the authenticated call through the gateway proves the
# secured registry-v0 route serves the same API.
step_kagent_registry() {
  log "Kagent step g: registry runtime and URL consistency"
  split_response "$(in_cluster "${REG_BASE}/v0/runtimes" < /dev/null)"
  expect_eq "direct in-cluster /v0/runtimes without a token (the kagent path) returns 200" 200 "${RESP_STATUS}"
  expect_eq "kubernetes-default runtime is listed with type Kubernetes" "Kubernetes" \
    "$(jq -r '.items[]? | select(.metadata.name == "kubernetes-default") | .spec.type' <<<"${RESP_BODY}")"
  # A fresh token: the one from step 2 may be near expiry on a slow run.
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  local auth=(-H "Authorization: Bearer ${OIDC_TOKEN}")
  split_response "$(in_cluster ${auth[@]+"${auth[@]}"} "${GW_REG_BASE}/runtimes" < /dev/null)"
  expect_eq "GET /v0/runtimes through the gateway with lab-agent returns 200" 200 "${RESP_STATUS}"
  expect_eq "kagent RemoteMCPServer URL equals the registry entry URL" "${MCP_URL}" \
    "$(kc -n "${KAGENT_NS}" get remotemcpserver "${KAGENT_MCP_SERVER}" -o jsonpath='{.spec.url}')"
}

# step_deploy_runtime: the registry-owned deploy-to-runtime scenario. Applies the catalog Agent
# artifact (source.image pointing at the local-registry image built by up.sh) and the Deployment
# artifact through the secured /v0 route, waits for the registry-created rollout in the agentregistry
# namespace, reads the deployment back from /v0/deployments, and invokes the deployed agent over A2A.
step_deploy_runtime() {
  log "Kagent step r: registry-owned deploy-to-runtime (Agent + Deployment artifacts)"
  ensure_local_registry
  build_push_owned_agent
  # A fresh token: the one from step 14 may be near expiry on a slow run.
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  AGENT_TOKEN="${OIDC_TOKEN}"
  local tmp auth=(-H "Authorization: Bearer ${AGENT_TOKEN}")
  tmp="$(mktemp -d)"
  cat > "${tmp}/agent.yaml" <<EOF
apiVersion: ar.dev/v1alpha1
kind: Agent
metadata:
  name: registry-owned-agent
spec:
  source:
    image: ${OWNED_AGENT_IMAGE}
  description: Registry-owned echo A2A agent deployed by agentregistry
EOF
  http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/agent.yaml" ${auth[@]+"${auth[@]}"}
  expect_eq "registry-owned agent artifact apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "registry-owned agent artifact apply result" "${RESP_BODY}"
  cat > "${tmp}/deployment.yaml" <<EOF
apiVersion: ar.dev/v1alpha1
kind: Deployment
metadata:
  name: registry-owned-agent
spec:
  targetRef:
    kind: Agent
    name: registry-owned-agent
    tag: latest
  runtimeRef:
    kind: Runtime
    name: kubernetes-default
EOF
  http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/deployment.yaml" ${auth[@]+"${auth[@]}"}
  expect_eq "registry-owned deployment artifact apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "registry-owned deployment artifact apply result" "${RESP_BODY}"
  rollout_ok "${AR_NS}" "registry-owned-agent-latest-registry-owned-a" "${KAGENT_ROLLOUT_TIMEOUT}"
  pass "the registry deployed its agent pod into the agentregistry namespace"
  http_get "${GW_REG_BASE}/deployments?limit=50" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "GET /v0/deployments lists the registry-owned deployment" "registry-owned-agent" \
    "$(jq -r '[.items[]?.metadata.name | select(. == "registry-owned-agent")] | first // empty' <<<"${RESP_BODY}")"
  expect_nonempty "the registry-owned deployment has runtime conditions" \
    "$(jq -r '[.items[] | select(.metadata.name == "registry-owned-agent") | .status.conditions[]?.type] | first // empty' <<<"${RESP_BODY}")"
  local svc="http://registry-owned-agent-latest-registry-owned-a.${AR_NS}.svc.cluster.local:8080"
  split_response "$(printf '%s' '{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m1","kind":"message","parts":[{"kind":"text","text":"hello registry"}]}}}' \
    | in_cluster -X POST -H 'Content-Type: application/json' --data-binary @- "${svc}/")"
  expect_eq "A2A message/send to the deployed agent status" 200 "${RESP_STATUS}"
  if [[ "${RESP_BODY}" == *"registry-owned echo: hello registry"* ]]; then
    pass "the deployed agent answered over A2A"
  else
    fail "the deployed agent did not answer: ${RESP_BODY:0:200}"
  fi

  # Registry-owned MCP server deployment: an MCPServer artifact with a source package (the lab's
  # Streamable HTTP echo image) and a Deployment artifact targeting it. transport.type must be
  # "stdio" or "http" (registry validation) and carries the port and path of the MCP endpoint.
  build_push_owned_mcp
  cat > "${tmp}/mcp.yaml" <<EOF
apiVersion: ar.dev/v1alpha1
kind: MCPServer
metadata:
  name: registry-owned-mcp
spec:
  description: Registry-owned MCP server deployed by agentregistry (streamable HTTP echo)
  source:
    package:
      origin:
        type: oci
        identifier: ${OWNED_MCP_IMAGE}
        oci:
          serverName: registry-owned-mcp
      transport:
        type: http
        port: 8000
        path: /mcp
EOF
  http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/mcp.yaml" ${auth[@]+"${auth[@]}"}
  expect_eq "registry-owned MCP server artifact apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "registry-owned MCP server artifact apply result" "${RESP_BODY}"
  cat > "${tmp}/mcp-deployment.yaml" <<EOF
apiVersion: ar.dev/v1alpha1
kind: Deployment
metadata:
  name: registry-owned-mcp
spec:
  env:
    KAGENT_NAMESPACE: ${AR_NS}
  runtimeRef:
    kind: Runtime
    name: kubernetes-default
  targetRef:
    kind: MCPServer
    name: registry-owned-mcp
    tag: latest
EOF
  http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/mcp-deployment.yaml" ${auth[@]+"${auth[@]}"}
  expect_eq "registry-owned MCP deployment artifact apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "registry-owned MCP deployment artifact apply result" "${RESP_BODY}"
  rollout_ok "${AR_NS}" "registry-owned-mcp-registry-owned-m" "${KAGENT_ROLLOUT_TIMEOUT}"
  pass "the registry deployed its MCP server pod into the agentregistry namespace"
  http_get "${GW_REG_BASE}/deployments?limit=50" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "GET /v0/deployments lists both registry-owned targets" "Agent,MCPServer" \
    "$(jq -r '[.items[]?.spec.targetRef.kind | select(. == "Agent" or . == "MCPServer")] | unique | sort | join(",")' <<<"${RESP_BODY}")"
  local owned_mcp="http://registry-owned-mcp-registry-owned-m.${AR_NS}.svc.cluster.local:8000/mcp"
  MCP_SESSION=""
  mcp_post "${owned_mcp}" "$(mcp_initialize_body)"
  expect_eq "MCP initialize on the deployed MCP server status" 200 "${RESP_STATUS}"
  MCP_SESSION="$(awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' <<<"${RESP_HEADERS}")"
  expect_nonempty "MCP session header returned by the deployed MCP server" "${MCP_SESSION}"
  mcp_post "${owned_mcp}" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
  expect_eq "tool 'echo' is listed by the deployed MCP server" "echo" \
    "$(json_of "${RESP_BODY}" | jq -r '[.result.tools[]?.name | select(. == "echo")] | first // empty')"
  mcp_post "${owned_mcp}" '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hello registry"}}}'
  expect_eq "tools/call echo status on the deployed MCP server" 200 "${RESP_STATUS}"
  if [[ "$(json_of "${RESP_BODY}")" == *"registry-owned mcp echo: hello registry"* ]]; then
    pass "the deployed MCP server echoed the tool call"
  else
    fail "the deployed MCP server did not echo: ${RESP_BODY:0:200}"
  fi
  MCP_SESSION=""
  rm -rf "${tmp}"
}

# step_hosted_models: the optional hosted tier. Skipped entirely when OPENROUTER_API_KEY is not set.
# With a key: the ModelConfig and hosted agent are applied, the free models answer direct OpenRouter
# chats from the client pod (key read from the Secret, sent as a header, never printed), and the
# hosted agent answers over A2A (its tool traffic crosses the gateway via gateway-fetch).
step_hosted_models() {
  if [[ -z "${OPENROUTER_API_KEY:-}" ]]; then
    log "Kagent step o: hosted models skipped (OPENROUTER_API_KEY is not set)"
    return 0
  fi
  log "Kagent step o: hosted models via OpenRouter (${HOSTED_MODEL}, ${HOSTED_MODEL_EXTRA})"
  ensure_openrouter_secret
  apply_manifest profiles/kagent/manifests/hosted-model.yaml
  poll 180 "ModelConfig ${HOSTED_MODEL_CONFIG} accepted" \
    bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get modelconfig ${HOSTED_MODEL_CONFIG} -o json | jq -e '.status.conditions[]? | select(.type == \"Accepted\" and .status == \"True\")'"
  pass "ModelConfig ${HOSTED_MODEL_CONFIG} is Accepted"
  rollout_ok "${KAGENT_NS}" "${HOSTED_AGENT}" "${HOSTED_ROLLOUT_TIMEOUT}"
  local key body m
  key="$(openrouter_key)"
  for m in "${HOSTED_MODEL}" "${HOSTED_MODEL_EXTRA}"; do
    body="$(jq -nc --arg m "${m}" --arg p "${LLM_PING_PROMPT}" \
      '{model: $m, messages: [{role: "user", content: $p}], max_tokens: 64}')"
    split_response "$(printf '%s' "${body}" | kc -n "${DEMO_NS}" exec -i "${E2E_CLIENT_POD}" -- curl -sS -D - -o - \
      --max-time "${E2E_LLM_TIMEOUT}" -X POST -H "Authorization: Bearer ${key}" \
      -H 'Content-Type: application/json' --data-binary @- "${OPENROUTER_BASE_URL}/chat/completions")"
    expect_eq "hosted model ${m} chat completion status" 200 "${RESP_STATUS}"
    expect_nonempty "hosted model ${m} chat completion has non-empty content" \
      "$(jq -r '.choices[0].message.content // empty' <<<"${RESP_BODY}")"
  done
  split_response "$(printf '%s' '{"jsonrpc":"2.0","id":"h1","method":"message/send","params":{"message":{"role":"user","messageId":"h-msg-1","parts":[{"kind":"text","text":"Say hello in one short sentence."}]}}}' \
    | in_cluster --max-time "${E2E_AGENT_TIMEOUT}" -X POST -H 'Content-Type: application/json' \
    --data-binary @- "http://kagent-controller.${KAGENT_NS}.svc.cluster.local:${KAGENT_CONTROLLER_PORT}/api/a2a/${KAGENT_NS}/${HOSTED_AGENT}/")"
  expect_eq "hosted agent A2A message/send status" 200 "${RESP_STATUS}"
  expect_nonempty "hosted agent reply text is non-empty" \
    "$(json_of "${RESP_BODY}" | jq -r '[.. | objects | select(.kind? == "text") | .text // empty] | join(" ")')"
}

# kagent_steps: run the kagent checks in order. The fleet MCP servers and skills are already checked
# by the core steps (11-13); this profile adds the fleet agents (the kagent side of the fleet).
kagent_steps() {
  step_kagent_policies
  step_kagent_llm
  step_model_fleet
  step_hosted_models
  step_kagent_guard
  step_kagent_ratelimit
  step_kagent_crs
  step_kagent_a2a
  step_kagent_gateway_evidence
  step_kagent_registry
  step_fleet_agents
  step_deploy_runtime
}

# step_fleet_agents: every fleet agent is Ready and its RemoteMCPServer discovered the fetch tool.
# The counts were set by the core fleet steps (ensure_fleet_counts); apply_fleet_agents is idempotent
# and also called by up.sh kagent.
step_fleet_agents() {
  log "Fleet step 4: ${FLEET_AGENTS} fleet agent(s) healthy (the kagent side of the fleet)"
  apply_fleet_agents
  local i
  for ((i = 1; i <= FLEET_AGENTS; i++)); do
    poll 180 "RemoteMCPServer fleet-mcp-${i} discovered tool fetch" \
      bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get remotemcpserver fleet-mcp-${i} -o json | jq -e '[.. | objects | .name? // empty] | index(\"fetch\")'"
    pass "RemoteMCPServer fleet-mcp-${i} discovered the fetch tool"
    poll 300 "Agent fleet-agent-${i} Ready" \
      bash -c "kubectl --context ${KUBE_CONTEXT} -n ${KAGENT_NS} get agent fleet-agent-${i} -o json | jq -e '.status.conditions[]? | select(.type == \"Ready\" and .status == \"True\")'"
    pass "Agent fleet-agent-${i} is Ready"
  done
}
