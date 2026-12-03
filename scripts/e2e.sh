#!/usr/bin/env bash
# End-to-end scenario: agentgateway + agentregistry + demo MCP server, all driven from inside the cluster.
# Exits 0 when every check passes; exits 1 at the first failed check. Re-runnable.
# Usage: scripts/e2e.sh [core|kagent]   (default: auto-detect; kagent when the kagent namespace exists)
set -euo pipefail
export MSYS_NO_PATHCONV=1
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REG_BASE="http://${AR_SVC}.${AR_NS}.svc.cluster.local:${AR_HTTP_PORT}"
GW_BASE="http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local"
MCP_PROTOCOL_VERSION="2025-06-18"
CHECKS=0
MCP_URL=""
MCP_SESSION=""
RESP_STATUS=""
RESP_HEADERS=""
RESP_BODY=""

# pass <text>: record and print a passing check.
pass() { CHECKS=$((CHECKS + 1)); printf 'PASS: %s\n' "$*"; }
# fail <text>: print a failing check and exit non-zero.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# expect_eq <description> <expected> <actual>: pass when equal, fail otherwise.
expect_eq() {
  if [[ "$3" == "$2" ]]; then pass "$1 (= $3)"; else fail "$1: expected '$2', got '$3'"; fi
}
# expect_apply_ok <description> <body> [status]: pass when the apply response has one result with no error
# and a status of created, configured or unchanged (or exactly <status> when given).
expect_apply_ok() {
  local status
  status="$(jq -r '.results[0].status // empty' <<<"$2")"
  local errors
  errors="$(jq -r '[.results[]? | .error // empty] | join(",")' <<<"$2")"
  if [[ -n "${errors}" ]]; then fail "$1: apply reported error: ${errors}"; fi
  if [[ -n "${3:-}" ]]; then expect_eq "$1" "$3" "${status}"; return; fi
  case "${status}" in
    created|configured|unchanged) pass "$1 (status ${status})" ;;
    *) fail "$1: unexpected apply status '${status}'" ;;
  esac
}

# expect_nonempty <description> <value>: pass when the value is not empty.
expect_nonempty() {
  if [[ -n "$2" ]]; then pass "$1"; else fail "$1: value is empty"; fi
}

# ensure_client: create or reuse the long-lived in-cluster curl pod.
ensure_client() {
  apply_manifest manifests/demo/e2e-client.yaml
  kc -n "${DEMO_NS}" wait --for=condition=Ready "pod/${E2E_CLIENT_POD}" --timeout=120s \
    || fail "client pod ${E2E_CLIENT_POD} not Ready"
}

# in_cluster <curl args...>: run curl inside the client pod. Stdin is forwarded to curl.
# Output is the response headers, a blank line, then the body (curl -D - -o -).
in_cluster() {
  kc -n "${DEMO_NS}" exec -i "${E2E_CLIENT_POD}" -- curl -sS -D - -o - "$@"
}

# split_response <raw>: fill RESP_STATUS, RESP_HEADERS and RESP_BODY from a raw in_cluster dump.
split_response() {
  local raw
  raw="$(printf '%s\n' "$1" | tr -d '\r')"
  RESP_HEADERS="$(sed '/^$/q' <<<"${raw}")"
  RESP_BODY="$(sed '1,/^$/d' <<<"${raw}")"
  RESP_STATUS="$(head -n1 <<<"${RESP_HEADERS}" | awk '{print $2}')"
}

# json_of <body>: return the JSON payload, unwrapping Streamable HTTP SSE "data:" lines when present.
json_of() {
  if grep -q '^data:' <<<"$1"; then
    sed -n 's/^data: \{0,1\}//p' <<<"$1" | tail -n1
  else
    printf '%s' "$1"
  fi
}

# http_get <url>: GET from inside the cluster into RESP_* variables.
http_get() {
  split_response "$(in_cluster "$1" < /dev/null)"
}

# http_post_yaml <url> <file>: POST a YAML file from inside the cluster into RESP_* variables.
http_post_yaml() {
  split_response "$(in_cluster -X POST -H 'Content-Type: application/yaml' --data-binary @- "$1" < "$2")"
}

# mcp_post <json>: POST one JSON-RPC message to the MCP endpoint with the current session, into RESP_*.
mcp_post() {
  local extra=()
  if [[ -n "${MCP_SESSION}" ]]; then extra=(-H "Mcp-Session-Id: ${MCP_SESSION}"); fi
  split_response "$(printf '%s' "$1" | in_cluster -X POST \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "MCP-Protocol-Version: ${MCP_PROTOCOL_VERSION}" \
    ${extra[@]+"${extra[@]}"} --data-binary @- "${MCP_URL}")"
}

# route_condition_true <type>: succeed when the HTTPRoute parent has the condition with status True.
route_condition_true() {
  kc -n "${DEMO_NS}" get httproute mcp -o json \
    | jq -e --arg t "$1" '[.status.parents[]?.conditions[]? | select(.type == $t and .status == "True")] | length > 0' >/dev/null
}

# step_preflight: rollouts, demo workload, and route acceptance.
step_preflight() {
  log "Step 1: preflight"
  rollout_ok "${AGW_NS}" "${AGW_CONTROLLER_DEPLOY}"
  rollout_ok "${AGW_NS}" "${AGW_PROXY_DEPLOY}"
  rollout_ok "${AR_NS}" "${AR_DEPLOY}"
  apply_manifest manifests/demo/mcp-server.yaml
  apply_manifest manifests/demo/mcp-backend.yaml
  rollout_ok "${DEMO_NS}" "${DEMO_MCP_DEPLOY}"
  ensure_client
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp Accepted=True" route_condition_true Accepted
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp ResolvedRefs=True" route_condition_true ResolvedRefs
  pass "HTTPRoute demo/mcp: Accepted=True and ResolvedRefs=True"
}

# step_registry_health: the registry health endpoint answers 200.
step_registry_health() {
  log "Step 2: registry health"
  http_get "${REG_BASE}/v0/health"
  expect_eq "GET /v0/health status" 200 "${RESP_STATUS}"
}

# step_register: apply the MCP catalog entry twice; both must succeed.
step_register() {
  log "Step 3: register catalog entry (POST /v0/apply)"
  local file="${REPO_ROOT}/manifests/demo/registry-entry.yaml"
  http_post_yaml "${REG_BASE}/v0/apply" "${file}"
  if [[ "${RESP_STATUS}" == "401" || "${RESP_STATUS}" == "403" ]]; then
    fail "POST /v0/apply returned ${RESP_STATUS}: auth is required; see https://aregistry.ai/docs/reference/helm.md"
  fi
  expect_eq "first POST /v0/apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "first apply result" "${RESP_BODY}"
  http_post_yaml "${REG_BASE}/v0/apply" "${file}"
  expect_eq "second POST /v0/apply status (idempotent)" 200 "${RESP_STATUS}"
  expect_apply_ok "second apply result is unchanged" "${RESP_BODY}" unchanged
}

# step_discover: read the MCP server back from the registry and set MCP_URL from it.
step_discover() {
  log "Step 4: discover the MCP server from the registry"
  http_get "${REG_BASE}/v0/mcpservers/gateway-fetch-mcp"
  expect_eq "GET /v0/mcpservers/gateway-fetch-mcp status" 200 "${RESP_STATUS}"
  expect_eq "registry remote.type" "streamable-http" "$(jq -r '.spec.remote.type' <<<"${RESP_BODY}")"
  MCP_URL="$(jq -r '.spec.remote.url' <<<"${RESP_BODY}")"
  expect_nonempty "registry remote.url discovered (${MCP_URL})" "${MCP_URL}"
}

# step_invoke: MCP handshake, tool discovery and a tool call, all through the gateway URL.
step_invoke() {
  log "Step 5: invoke the MCP server through the gateway"
  local init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"agw-registry-e2e","version":"0.1.0"}}}'
  mcp_post "${init}"
  expect_eq "initialize status" 200 "${RESP_STATUS}"
  MCP_SESSION="$(awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' <<<"${RESP_HEADERS}")"
  expect_nonempty "mcp-session-id header returned by initialize" "${MCP_SESSION}"
  expect_eq "initialize result protocolVersion" "${MCP_PROTOCOL_VERSION}" "$(json_of "${RESP_BODY}" | jq -r '.result.protocolVersion')"

  mcp_post '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  expect_eq "notifications/initialized status (accepted)" "202" "${RESP_STATUS}"

  mcp_post '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
  expect_eq "tools/list status" 200 "${RESP_STATUS}"
  expect_eq "tool 'fetch' is listed" "fetch" "$(json_of "${RESP_BODY}" | jq -r '[.result.tools[]?.name | select(. == "fetch")] | first // empty')"

  local call='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fetch","arguments":{"url":"'"${REG_BASE}"'/v0/health"}}}'
  mcp_post "${call}"
  expect_eq "tools/call status" 200 "${RESP_STATUS}"
  local text
  text="$(json_of "${RESP_BODY}" | jq -r '.result.content[0].text // empty')"
  expect_nonempty "fetch result content is non-empty" "${text}"
  if [[ "${text}" == *'"status":"ok"'* ]]; then
    pass "fetch result contains the registry health payload"
  else
    fail "fetch result does not contain the health payload: ${text:0:200}"
  fi
  expect_eq "fetch result is not an error" "false" "$(json_of "${RESP_BODY}" | jq -r '.result.isError // false')"
}

# step_negative: unknown registry entry and unknown gateway path both return 404.
step_negative() {
  log "Step 6: negative checks"
  http_get "${REG_BASE}/v0/mcpservers/does-not-exist"
  expect_eq "unknown registry entry returns 404" 404 "${RESP_STATUS}"
  http_get "${GW_BASE}/not-mcp"
  expect_eq "unknown gateway path returns 404" 404 "${RESP_STATUS}"
}

# resolve_profile [core|kagent]: explicit argument wins; otherwise kagent when its namespace exists.
resolve_profile() {
  if [[ -n "${1:-}" ]]; then
    parse_profile "$1"
  elif kc get namespace "${KAGENT_NS}" >/dev/null 2>&1; then
    printf 'kagent'
  else
    printf 'core'
  fi
}

main() {
  local profile
  profile="$(resolve_profile "${1:-}")"
  log "E2E profile: ${profile}"
  step_preflight
  step_registry_health
  step_register
  step_discover
  step_invoke
  step_negative
  if [[ "${profile}" == "kagent" ]]; then
    # shellcheck source=../profiles/kagent/e2e.sh
    source "${REPO_ROOT}/profiles/kagent/e2e.sh"
    kagent_steps
  fi
  printf '\nE2E PASSED: %d checks, 0 failed (profile %s)\n' "${CHECKS}" "${profile}"
}

main "$@"
