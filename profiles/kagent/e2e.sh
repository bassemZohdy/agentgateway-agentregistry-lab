#!/usr/bin/env bash
# Sourced, not executed. Set the same shell options as the other scripts.
set -euo pipefail
export MSYS_NO_PATHCONV=1
# Extra checks for the kagent profile. Sourced by scripts/e2e.sh after the core checks, so the helpers
# (in_cluster, split_response, json_of, expect_eq, expect_nonempty, pass, fail, poll, rollout_ok) are already defined.
# Every LLM call is slow on CPU, so timeouts come from E2E_LLM_TIMEOUT and E2E_AGENT_TIMEOUT.

LLM_BASE="http://ollama.${LLM_NS}.svc.cluster.local:11434"
KAGENT_A2A_URL="http://kagent-controller.${KAGENT_NS}.svc.cluster.local:${KAGENT_CONTROLLER_PORT}/api/a2a/${KAGENT_NS}/${KAGENT_AGENT}/"

# step_kagent_llm: Ollama is ready, the model is present, and a chat completion through the gateway works.
step_kagent_llm() {
  log "Kagent step a: Ollama ready with model ${LLM_MODEL}"
  rollout_ok "${LLM_NS}" "${OLLAMA_DEPLOY}" "${LLM_ROLLOUT_TIMEOUT}"
  split_response "$(in_cluster "${LLM_BASE}/api/tags" < /dev/null)"
  expect_eq "Ollama /api/tags status" 200 "${RESP_STATUS}"
  expect_nonempty "model ${LLM_MODEL} is listed by Ollama" \
    "$(jq -r --arg m "${LLM_MODEL}" '.models[]? | select(.name == $m) | .name' <<<"${RESP_BODY}")"

  log "Kagent step b: chat completion through agentgateway (/v1)"
  local body
  body="$(jq -nc --arg m "${LLM_MODEL}" \
    '{model: $m, messages: [{role: "user", content: "Reply with one short word: pong"}], max_tokens: 16, stream: false}')"
  split_response "$(printf '%s' "${body}" | in_cluster --max-time "${E2E_LLM_TIMEOUT}" -X POST \
    -H 'Content-Type: application/json' --data-binary @- "http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local/v1/chat/completions")"
  expect_eq "chat completion status" 200 "${RESP_STATUS}"
  expect_nonempty "chat completion has non-empty content" \
    "$(jq -r '.choices[0].message.content // empty' <<<"${RESP_BODY}")"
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
# and /api/chat (the kagent agent's Ollama provider, step d).
step_kagent_gateway_evidence() {
  log "Kagent step e: gateway logs show LLM traffic on /v1/chat/completions and /api/chat"
  local logs path hits
  logs="$(kc -n "${AGW_NS}" logs "deploy/${AGW_PROXY_DEPLOY}" --tail=5000)"
  for path in /v1/chat/completions /api/chat; do
    hits="$(grep -cE "http\.path=${path}([[:space:]]|\$)" <<<"${logs}" || true)"
    if (( hits > 0 )); then pass "agentgateway-proxy logged ${hits} request(s) to ${path}"; else fail "no ${path} request in agentgateway-proxy logs"; fi
  done
}

# step_kagent_registry: the registry lists the kubernetes-default runtime, and its MCP URL matches the kagent RemoteMCPServer.
step_kagent_registry() {
  log "Kagent step g: registry runtime and URL consistency"
  split_response "$(in_cluster "${REG_BASE}/v0/runtimes" < /dev/null)"
  expect_eq "runtimes list status" 200 "${RESP_STATUS}"
  expect_eq "kubernetes-default runtime is listed with type Kubernetes" "Kubernetes" \
    "$(jq -r '.items[]? | select(.metadata.name == "kubernetes-default") | .spec.type' <<<"${RESP_BODY}")"
  expect_eq "kagent RemoteMCPServer URL equals the registry entry URL" "${MCP_URL}" \
    "$(kc -n "${KAGENT_NS}" get remotemcpserver "${KAGENT_MCP_SERVER}" -o jsonpath='{.spec.url}')"
}

# kagent_steps: run the kagent checks in order.
kagent_steps() {
  step_kagent_llm
  step_kagent_crs
  step_kagent_a2a
  step_kagent_gateway_evidence
  step_kagent_registry
}
