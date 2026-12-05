#!/usr/bin/env bash
# End-to-end scenario: agentgateway + agentregistry + demo MCP server, all driven from inside the cluster.
# Exits 0 when every check passes; exits 1 at the first failed check. Re-runnable.
# Usage: scripts/e2e.sh [core|kagent]   (default: auto-detect; kagent when the kagent namespace exists)
set -euo pipefail
export MSYS_NO_PATHCONV=1
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# Demo fleet: MCP servers and skills are checked by the core E2E; agents by the kagent profile.
# shellcheck source=fleet.sh
source "$(dirname "${BASH_SOURCE[0]}")/fleet.sh"

REG_BASE="http://${AR_SVC}.${AR_NS}.svc.cluster.local:${AR_HTTP_PORT}"
GW_BASE="http://${AGW_PROXY_SVC}.${AGW_NS}.svc.cluster.local"
GW_REG_BASE="${GW_BASE}/v0"      # the registry API through the gateway (secured registry-v0 route)
REG_ROUTE_NS="${AR_NS}"          # the registry route and its policies live in the agentregistry namespace
MCP_PROTOCOL_VERSION="2025-06-18"
CHECKS=0
MCP_URL=""
MCP_SESSION=""
SECURE_URL=""
KC_TOKEN_URL="${KEYCLOAK_ISSUER}/protocol/openid-connect/token"
OIDC_TOKEN=""     # set by fetch_token; tokens are never printed
AGENT_TOKEN=""    # lab-agent: has the mcp-user role
GUEST_TOKEN=""    # lab-guest: valid token without the mcp-user role
SECURE_TOKEN=""   # the bearer token for /mcp-secure in the rate-limit burst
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

# http_get <url> [curl args...]: GET from inside the cluster into RESP_* variables.
# Extra curl arguments (for example an Authorization header) are passed through.
http_get() {
  local url="$1"
  shift
  local extra=("$@")
  split_response "$(in_cluster ${extra[@]+"${extra[@]}"} "$url" < /dev/null)"
}

# http_post_yaml <url> <file> [curl args...]: POST a YAML file from inside the cluster into RESP_* variables.
http_post_yaml() {
  local url="$1" file="$2"
  shift 2
  local extra=("$@")
  split_response "$(in_cluster ${extra[@]+"${extra[@]}"} -X POST -H 'Content-Type: application/yaml' --data-binary @- "$url" < "$file")"
}

# mcp_post <url> <json> [curl header args...]: POST one JSON-RPC message with the current session, into RESP_*.
# Extra headers (for example the Authorization header of the secured route) are passed as curl arguments.
mcp_post() {
  local url="$1" json="$2"
  shift 2
  local extra=("$@")
  if [[ -n "${MCP_SESSION}" ]]; then extra+=(-H "Mcp-Session-Id: ${MCP_SESSION}"); fi
  split_response "$(printf '%s' "${json}" | in_cluster -X POST \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "MCP-Protocol-Version: ${MCP_PROTOCOL_VERSION}" \
    ${extra[@]+"${extra[@]}"} --data-binary @- "${url}")"
}

# mcp_initialize_body: the JSON-RPC initialize request used by every MCP check.
mcp_initialize_body() {
  printf '%s' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"agw-registry-e2e","version":"0.1.0"}}}'
}

# route_condition_true <route> <type> [namespace]: succeed when the HTTPRoute parent has the condition with
# status True. The namespace defaults to the demo namespace (the MCP routes).
route_condition_true() {
  kc -n "${3:-${DEMO_NS}}" get httproute "$1" -o json \
    | jq -e --arg t "$2" '[.status.parents[]?.conditions[]? | select(.type == $t and .status == "True")] | length > 0' >/dev/null
}

# policy_condition_true <policy> <type> [namespace]: succeed when the AgentgatewayPolicy has the condition on any
# ancestor with status True. The namespace defaults to the demo namespace (the MCP policies).
policy_condition_true() {
  kc -n "${3:-${DEMO_NS}}" get agentgatewaypolicy "$1" -o json \
    | jq -e --arg t "$2" '[.status.ancestors[]?.conditions[]? | select(.type == $t and .status == "True")] | length > 0' >/dev/null
}

# step_preflight: rollouts, Keycloak (idempotent apply), demo workload (open and secured routes, policies),
# the secured registry route, and route acceptance.
step_preflight() {
  log "Step 1: preflight"
  rollout_ok "${AGW_NS}" "${AGW_CONTROLLER_DEPLOY}"
  rollout_ok "${AGW_NS}" "${AGW_PROXY_DEPLOY}"
  rollout_ok "${AR_NS}" "${AR_DEPLOY}"
  apply_keycloak
  rollout_ok "${KEYCLOAK_NS}" "${KEYCLOAK_DEPLOY}" "${KEYCLOAK_ROLLOUT_TIMEOUT}"
  pass "Keycloak deployment ${KEYCLOAK_NS}/${KEYCLOAK_DEPLOY} is ready"
  apply_demo
  apply_registry_route
  rollout_ok "${DEMO_NS}" "${DEMO_MCP_DEPLOY}"
  ensure_client
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp Accepted=True" route_condition_true mcp Accepted
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp ResolvedRefs=True" route_condition_true mcp ResolvedRefs
  pass "HTTPRoute demo/mcp: Accepted=True and ResolvedRefs=True"
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute registry-v0 Accepted=True" route_condition_true registry-v0 Accepted "${REG_ROUTE_NS}"
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute registry-v0 ResolvedRefs=True" route_condition_true registry-v0 ResolvedRefs "${REG_ROUTE_NS}"
  pass "HTTPRoute ${REG_ROUTE_NS}/registry-v0: Accepted=True and ResolvedRefs=True"
}

# step_registry: the secured /v0 registry route through the gateway. The three policies are accepted and
# attached; a request without a token gets 401, a valid token without the mcp-user role gets 403, and the
# agent's token gets a 200 from the registry health endpoint through the gateway.
step_registry() {
  log "Step 3: registry API through the gateway (secured /v0 route, JWT, role and rate-limit policies)"
  local policy
  for policy in registry-v0-jwt registry-v0-authz registry-v0-ratelimit; do
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${REG_ROUTE_NS}/${policy} Accepted=True" policy_condition_true "${policy}" Accepted "${REG_ROUTE_NS}"
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${REG_ROUTE_NS}/${policy} Attached=True" policy_condition_true "${policy}" Attached "${REG_ROUTE_NS}"
    pass "AgentgatewayPolicy ${REG_ROUTE_NS}/${policy}: Accepted=True and Attached=True"
  done
  http_get "${GW_REG_BASE}/health"
  expect_eq "GET /v0/health through the gateway without a token returns 401" 401 "${RESP_STATUS}"
  http_get "${GW_REG_BASE}/health" -H "Authorization: Bearer ${GUEST_TOKEN}"
  expect_eq "GET /v0/health through the gateway with lab-guest (no role) returns 403" 403 "${RESP_STATUS}"
  http_get "${GW_REG_BASE}/health" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "GET /v0/health through the gateway with lab-agent returns 200" 200 "${RESP_STATUS}"
}

# step_register: apply the MCP catalog entry through the secured gateway route; both applies must succeed.
# The registry entry URL itself is unchanged (the gateway /mcp route); only the apply call is authenticated.
step_register() {
  log "Step 4: register catalog entry (POST /v0/apply through the gateway)"
  local file="${REPO_ROOT}/manifests/demo/registry-entry.yaml" auth=(-H "Authorization: Bearer ${AGENT_TOKEN}")
  http_post_yaml "${GW_REG_BASE}/apply" "${file}" ${auth[@]+"${auth[@]}"}
  expect_eq "first POST /v0/apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "first apply result" "${RESP_BODY}"
  http_post_yaml "${GW_REG_BASE}/apply" "${file}" ${auth[@]+"${auth[@]}"}
  expect_eq "second POST /v0/apply status (idempotent)" 200 "${RESP_STATUS}"
  expect_apply_ok "second apply result is unchanged" "${RESP_BODY}" unchanged
}

# step_discover: read the MCP server back from the registry through the gateway and set MCP_URL from it.
step_discover() {
  log "Step 5: discover the MCP server from the registry"
  local auth=(-H "Authorization: Bearer ${AGENT_TOKEN}")
  http_get "${GW_REG_BASE}/mcpservers/gateway-fetch-mcp" ${auth[@]+"${auth[@]}"}
  expect_eq "GET /v0/mcpservers/gateway-fetch-mcp status" 200 "${RESP_STATUS}"
  expect_eq "registry remote.type" "streamable-http" "$(jq -r '.spec.remote.type' <<<"${RESP_BODY}")"
  MCP_URL="$(jq -r '.spec.remote.url' <<<"${RESP_BODY}")"
  expect_nonempty "registry remote.url discovered (${MCP_URL})" "${MCP_URL}"
}

# mcp_session_checks <label> <url> [curl header args...]: handshake, tool discovery and a tool call through <url>.
# <label> prefixes every check message (empty for the open route). Auth headers are passed through to mcp_post.
mcp_session_checks() {
  local label="$1" url="$2"
  shift 2
  MCP_SESSION=""
  mcp_post "${url}" "$(mcp_initialize_body)" "$@"
  expect_eq "${label}initialize status" 200 "${RESP_STATUS}"
  MCP_SESSION="$(awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' <<<"${RESP_HEADERS}")"
  expect_nonempty "${label}mcp-session-id header returned by initialize" "${MCP_SESSION}"
  expect_eq "${label}initialize result protocolVersion" "${MCP_PROTOCOL_VERSION}" "$(json_of "${RESP_BODY}" | jq -r '.result.protocolVersion')"

  mcp_post "${url}" '{"jsonrpc":"2.0","method":"notifications/initialized"}' "$@"
  expect_eq "${label}notifications/initialized status (accepted)" "202" "${RESP_STATUS}"

  mcp_post "${url}" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' "$@"
  expect_eq "${label}tools/list status" 200 "${RESP_STATUS}"
  expect_eq "${label}tool 'fetch' is listed" "fetch" "$(json_of "${RESP_BODY}" | jq -r '[.result.tools[]?.name | select(. == "fetch")] | first // empty')"

  local call='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fetch","arguments":{"url":"'"${REG_BASE}"'/v0/health"}}}'
  mcp_post "${url}" "${call}" "$@"
  expect_eq "${label}tools/call status" 200 "${RESP_STATUS}"
  local text
  text="$(json_of "${RESP_BODY}" | jq -r '.result.content[0].text // empty')"
  expect_nonempty "${label}fetch result content is non-empty" "${text}"
  if [[ "${text}" == *'"status":"ok"'* ]]; then
    pass "${label}fetch result contains the registry health payload"
  else
    fail "${label}fetch result does not contain the health payload: ${text:0:200}"
  fi
  expect_eq "${label}fetch result is not an error" "false" "$(json_of "${RESP_BODY}" | jq -r '.result.isError // false')"
  MCP_SESSION=""
}

# step_invoke: MCP handshake, tool discovery and a tool call on the open /mcp route.
step_invoke() {
  log "Step 6: invoke the MCP server through the gateway"
  mcp_session_checks "" "${MCP_URL}"
}

# step_negative: unknown registry entry (through the gateway) and unknown gateway path both return 404.
step_negative() {
  log "Step 7: negative checks"
  local auth=(-H "Authorization: Bearer ${AGENT_TOKEN}")
  http_get "${GW_REG_BASE}/mcpservers/does-not-exist" ${auth[@]+"${auth[@]}"}
  expect_eq "unknown registry entry returns 404" 404 "${RESP_STATUS}"
  http_get "${GW_BASE}/not-mcp"
  expect_eq "unknown gateway path returns 404" 404 "${RESP_STATUS}"
}

# jwt_claims <token>: print the claims (payload) of a JWT as JSON. The header and the signature are not printed.
jwt_claims() {
  local payload="${1#*.}"
  payload="${payload%%.*}"
  payload="${payload//-/+}"
  payload="${payload//_//}"
  while (( ${#payload} % 4 != 0 )); do payload+="="; done
  printf '%s' "${payload}" | base64 -d
}

# fetch_token <client> <secret key>: client_credentials grant from Keycloak, requested from the in-cluster client pod.
# The client secret is read from the Secret and sent on stdin, never printed. Sets OIDC_TOKEN.
fetch_token() {
  local client="$1" key="$2" secret body
  secret="$(keycloak_client_secret "${key}")"
  [[ -n "${secret}" ]] || fail "client secret ${key} is empty in Secret ${KEYCLOAK_CLIENTS_SECRET}"
  body="grant_type=client_credentials&client_id=${client}&client_secret=${secret}"
  split_response "$(printf '%s' "${body}" | in_cluster -X POST \
    -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @- "${KC_TOKEN_URL}")"
  expect_eq "token request for ${client} returns 200" 200 "${RESP_STATUS}"
  OIDC_TOKEN="$(jq -r '.access_token // empty' <<<"${RESP_BODY}")"
  expect_nonempty "access token issued for ${client}" "${OIDC_TOKEN}"
}

# check_token_claims <client> <token> <has mcp-user role: true|false>: issuer, audience and role claims of a token.
check_token_claims() {
  local client="$1" claims
  claims="$(jwt_claims "$2")"
  expect_eq "${client} token iss is the Keycloak issuer" "${KEYCLOAK_ISSUER}" "$(jq -r '.iss' <<<"${claims}")"
  expect_eq "${client} token aud includes ${MCP_AUDIENCE}" true \
    "$(jq -r --arg a "${MCP_AUDIENCE}" '(.aud | if type == "array" then . else [.] end) | index($a) != null' <<<"${claims}")"
  expect_eq "${client} token has realm role ${MCP_ROLE} (expected $3)" "$3" \
    "$(jq -r --arg r "${MCP_ROLE}" '(.realm_access.roles // []) | index($r) != null' <<<"${claims}")"
}

# step_oidc: Keycloak's OIDC discovery document names the configured issuer, and both clients get tokens with the
# expected claims: lab-agent has the mcp-user role, lab-guest does not.
step_oidc() {
  log "Step 2: Keycloak OIDC (discovery and client_credentials tokens)"
  http_get "${KEYCLOAK_ISSUER}/.well-known/openid-configuration"
  expect_eq "OIDC discovery returns 200" 200 "${RESP_STATUS}"
  expect_eq "OIDC discovery issuer equals the configured issuer" "${KEYCLOAK_ISSUER}" \
    "$(jq -r '.issuer' <<<"${RESP_BODY}")"
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  AGENT_TOKEN="${OIDC_TOKEN}"
  check_token_claims "${LAB_AGENT_CLIENT}" "${AGENT_TOKEN}" true
  fetch_token "${LAB_GUEST_CLIENT}" lab-guest-secret
  GUEST_TOKEN="${OIDC_TOKEN}"
  check_token_claims "${LAB_GUEST_CLIENT}" "${GUEST_TOKEN}" false
}

# secure_initialize_ok: succeed when an authenticated initialize is accepted (used to wait for the bucket to refill).
secure_initialize_ok() {
  mcp_post "${SECURE_URL}" "$(mcp_initialize_body)" -H "Authorization: Bearer ${SECURE_TOKEN}"
  [[ "${RESP_STATUS}" == "200" && "${RESP_BODY}" != *"rate limit exceeded"* ]]
}

# step_secure: the JWT, role and rate-limit policies are accepted and attached. /mcp-secure rejects a missing or
# malformed token with 401 and a valid token without the mcp-user role with 403. The agent's token runs the full
# MCP session.
step_secure() {
  log "Step 8: secured route /mcp-secure (JWT, role and rate limit policies)"
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp-secure Accepted=True" route_condition_true mcp-secure Accepted
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp-secure ResolvedRefs=True" route_condition_true mcp-secure ResolvedRefs
  pass "HTTPRoute demo/mcp-secure: Accepted=True and ResolvedRefs=True"
  local policy
  for policy in mcp-secure-jwt mcp-secure-authz mcp-secure-ratelimit; do
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${policy} Accepted=True" policy_condition_true "${policy}" Accepted
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${policy} Attached=True" policy_condition_true "${policy}" Attached
    pass "AgentgatewayPolicy demo/${policy}: Accepted=True and Attached=True"
  done

  SECURE_URL="${GW_BASE}/mcp-secure"
  MCP_SESSION=""
  mcp_post "${SECURE_URL}" "$(mcp_initialize_body)"
  expect_eq "POST /mcp-secure without a token returns 401" 401 "${RESP_STATUS}"
  mcp_post "${SECURE_URL}" "$(mcp_initialize_body)" -H "Authorization: Bearer not-a-jwt"
  expect_eq "POST /mcp-secure with a malformed token returns 401" 401 "${RESP_STATUS}"
  mcp_post "${SECURE_URL}" "$(mcp_initialize_body)" -H "Authorization: Bearer ${GUEST_TOKEN}"
  expect_eq "POST /mcp-secure with a valid token without mcp-user returns 403" 403 "${RESP_STATUS}"

  mcp_session_checks "mcp-secure: " "${SECURE_URL}" -H "Authorization: Bearer ${AGENT_TOKEN}"
}

# step_secure_ratelimit: one in-cluster burst of authenticated requests must hit the limit (HTTP 429, or the
# MCP JSON-RPC "rate limit exceeded" error, which agentgateway returns with HTTP 200), then the bucket refills.
step_secure_ratelimit() {
  log "Step 9: rate limit on /mcp-secure (burst of ${E2E_RATE_BURST_REQUESTS} authenticated requests)"
  # A fresh token: the access token from step 7 may be close to expiry on a slow run.
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  SECURE_TOKEN="${OIDC_TOKEN}"
  local script='key="$1"; body="$2"; url="$3"; n="$4"; i=0
while [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  out="$(curl -sS -X POST -H "Authorization: Bearer $key" -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" -H "MCP-Protocol-Version: 2025-06-18" \
    --data-binary "$body" -w "\n%{http_code}" "$url")"
  code="$(printf "%s" "$out" | tail -n1)"
  if [ "$code" = 429 ] || printf "%s" "$out" | grep -q "rate limit exceeded"; then echo "$code limited"; else echo "$code ok"; fi
done'
  local results ok_count limited_count
  results="$(kc -n "${DEMO_NS}" exec -i "${E2E_CLIENT_POD}" -- sh -c "${script}" sh "${SECURE_TOKEN}" \
    "$(mcp_initialize_body)" "${SECURE_URL}" "${E2E_RATE_BURST_REQUESTS}")"
  ok_count="$(grep -c '^200 ok$' <<<"${results}" || true)"
  limited_count="$(grep -c ' limited$' <<<"${results}" || true)"
  printf '%s\n' "${results}" | sort | uniq -c | sed 's/^/  /'
  if (( ok_count >= 1 )); then pass "burst: ${ok_count} request(s) accepted with HTTP 200"; else fail "burst: no request was accepted"; fi
  if (( limited_count >= 1 )); then pass "burst: ${limited_count} request(s) rate limited (429 or rate limit error)"; else fail "burst: no request was rate limited"; fi
  poll "${E2E_RATE_REFILL_TIMEOUT}" "rate limit bucket refilled on /mcp-secure" secure_initialize_ok
  pass "rate limit bucket accepting requests again (authenticated initialize returned 200)"
}

# step_open_route_after_policies: the open /mcp route still works without a token once the secured policies exist.
step_open_route_after_policies() {
  log "Step 10: open route /mcp still needs no token after the policies are applied"
  MCP_SESSION=""
  mcp_post "${MCP_URL}" "$(mcp_initialize_body)"
  expect_eq "POST /mcp without a token returns 200" 200 "${RESP_STATUS}"
}

# step_fleet_apply: make sure the fleet MCP servers exist on this cluster (counts come from
# ConfigMap fleet-counts; random on the first run), and that every fleet HTTPRoute is accepted.
step_fleet_apply() {
  log "Step 11: demo fleet MCP servers (random 2-5 instances, counts persisted in the ConfigMap)"
  apply_fleet_mcps
  local i
  for ((i = 1; i <= FLEET_MCP; i++)); do
    poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp-fleet-${i} Accepted=True" route_condition_true "mcp-fleet-${i}" Accepted
    poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute mcp-fleet-${i} ResolvedRefs=True" route_condition_true "mcp-fleet-${i}" ResolvedRefs
    pass "HTTPRoute demo/mcp-fleet-${i}: Accepted=True and ResolvedRefs=True"
  done
}

# step_fleet_register: register the fleet MCP entries, skills and prompts in the catalog through the
# secured /v0 route (a fresh token), then read each entry back through the same route.
step_fleet_register() {
  log "Step 12: register ${FLEET_MCP} fleet MCP entries, ${FLEET_SKILLS} skills and ${FLEET_PROMPTS} prompts through the secured /v0 route"
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  local auth=(-H "Authorization: Bearer ${OIDC_TOKEN}")
  local tmp i
  tmp="$(mktemp -d)"
  for ((i = 1; i <= FLEET_MCP; i++)); do
    fleet_mcp_entry_yaml "${i}" > "${tmp}/mcp-${i}.yaml"
    http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/mcp-${i}.yaml" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet MCP gateway-fetch-mcp-${i} apply status" 200 "${RESP_STATUS}"
    expect_apply_ok "fleet MCP gateway-fetch-mcp-${i} apply result" "${RESP_BODY}"
    http_get "${GW_REG_BASE}/mcpservers/gateway-fetch-mcp-${i}" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet MCP gateway-fetch-mcp-${i} is registered" 200 "${RESP_STATUS}"
  done
  for ((i = 1; i <= FLEET_SKILLS; i++)); do
    fleet_skill_yaml "${i}" > "${tmp}/skill-${i}.yaml"
    http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/skill-${i}.yaml" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet skill fleet-skill-${i} apply status" 200 "${RESP_STATUS}"
    expect_apply_ok "fleet skill fleet-skill-${i} apply result" "${RESP_BODY}"
    http_get "${GW_REG_BASE}/skills/fleet-skill-${i}" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet skill fleet-skill-${i} is registered" 200 "${RESP_STATUS}"
  done
  for ((i = 1; i <= FLEET_PROMPTS; i++)); do
    fleet_prompt_yaml "${i}" > "${tmp}/prompt-${i}.yaml"
    http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/prompt-${i}.yaml" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet prompt fleet-prompt-${i} apply status" 200 "${RESP_STATUS}"
    expect_apply_ok "fleet prompt fleet-prompt-${i} apply result" "${RESP_BODY}"
    http_get "${GW_REG_BASE}/prompts/fleet-prompt-${i}" ${auth[@]+"${auth[@]}"}
    expect_eq "fleet prompt fleet-prompt-${i} is registered" 200 "${RESP_STATUS}"
  done
  rm -rf "${tmp}"
}

# step_fleet_invoke: a full MCP session on every fleet route (initialize, tools/list, tools/call).
step_fleet_invoke() {
  log "Step 13: MCP session on each of the ${FLEET_MCP} fleet routes"
  local i
  for ((i = 1; i <= FLEET_MCP; i++)); do
    mcp_session_checks "mcp-fleet-${i}: " "${GW_BASE}/mcp-fleet-${i}"
  done
}

# step_external_agent: the external A2A agent (namespace external, not managed by kagent or the
# registry) behind the governed gateway route. The three policies are accepted and attached; the agent
# card is served with its url rewritten to the gateway; a fresh token runs an A2A tasks/send round trip
# that echoes a unique marker back through the gateway.
step_external_agent() {
  log "Step 14: external A2A agent through the gateway (JWT, role and rate-limit policies)"
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute a2a-external Accepted=True" route_condition_true a2a-external Accepted "${A2A_NS}"
  poll "${ROUTE_POLL_TIMEOUT}" "HTTPRoute a2a-external ResolvedRefs=True" route_condition_true a2a-external ResolvedRefs "${A2A_NS}"
  pass "HTTPRoute ${A2A_NS}/a2a-external: Accepted=True and ResolvedRefs=True"
  local policy
  for policy in a2a-external-jwt a2a-external-authz a2a-external-ratelimit; do
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${A2A_NS}/${policy} Accepted=True" policy_condition_true "${policy}" Accepted "${A2A_NS}"
    poll "${ROUTE_POLL_TIMEOUT}" "policy ${A2A_NS}/${policy} Attached=True" policy_condition_true "${policy}" Attached "${A2A_NS}"
    pass "AgentgatewayPolicy ${A2A_NS}/${policy}: Accepted=True and Attached=True"
  done
  # Fresh tokens: the ones from step 2 may be near expiry on a slow run.
  fetch_token "${LAB_AGENT_CLIENT}" lab-agent-secret
  AGENT_TOKEN="${OIDC_TOKEN}"
  fetch_token "${LAB_GUEST_CLIENT}" lab-guest-secret
  GUEST_TOKEN="${OIDC_TOKEN}"
  http_get "${GW_BASE}${A2A_PATH}/.well-known/agent.json"
  expect_eq "external agent card without a token returns 401" 401 "${RESP_STATUS}"
  http_get "${GW_BASE}${A2A_PATH}/.well-known/agent.json" -H "Authorization: Bearer ${GUEST_TOKEN}"
  expect_eq "external agent card with lab-guest (no role) returns 403" 403 "${RESP_STATUS}"
  http_get "${GW_BASE}${A2A_PATH}/.well-known/agent.json" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "external agent card with lab-agent returns 200" 200 "${RESP_STATUS}"
  expect_eq "agent card url is rewritten to the gateway route" "true" \
    "$(jq -r --arg p "${GW_BASE}${A2A_PATH}" '(.url // "") | startswith($p)' <<<"${RESP_BODY}")"
  local marker="agw-registry-e2e-marker"
  local body='{"jsonrpc":"2.0","id":"1","method":"tasks/send","params":{"id":"1","message":{"role":"user","parts":[{"type":"text","text":"'"${marker}"'"}]}}}'
  split_response "$(printf '%s' "${body}" | in_cluster -X POST \
    -H "Authorization: Bearer ${AGENT_TOKEN}" -H 'Content-Type: application/json' \
    --data-binary @- "${GW_BASE}${A2A_PATH}")"
  expect_eq "A2A tasks/send status" 200 "${RESP_STATUS}"
  if [[ "${RESP_BODY}" == *"${marker}"* ]]; then
    pass "A2A tasks/send echoed the marker back through the gateway"
  else
    fail "A2A tasks/send did not echo the marker: ${RESP_BODY:0:200}"
  fi
  # Catalog registration: agentregistry 0.4.0 accepts a source-less Agent apply (metadata record).
  # The registry neither deploys nor owns the external agent; the record exists for discovery.
  local tmp
  tmp="$(mktemp -d)"
  cat > "${tmp}/agent.yaml" <<'EOF'
apiVersion: ar.dev/v1alpha1
kind: Agent
metadata:
  name: external-echo-agent
spec:
  description: External echo A2A agent, fronted by agentgateway
EOF
  http_post_yaml "${GW_REG_BASE}/apply" "${tmp}/agent.yaml" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "external agent catalog apply status" 200 "${RESP_STATUS}"
  expect_apply_ok "external agent catalog apply result" "${RESP_BODY}"
  http_get "${GW_BASE}/v0/agents/external-echo-agent" -H "Authorization: Bearer ${AGENT_TOKEN}"
  expect_eq "external agent is registered in the catalog" 200 "${RESP_STATUS}"
  rm -rf "${tmp}"
}

# step_catalog: every fleet artifact kind is listed by the registry through the secured /v0 route
# (MCP servers, skills, prompts and the external agent record), and unknown entries of the other
# kinds return 404 (the unknown-MCPServer 404 is covered in step 7).
step_catalog() {
  log "Step 15: catalog completeness through the secured /v0 route"
  local auth=(-H "Authorization: Bearer ${AGENT_TOKEN}") kind_path want i
  for kind_path in mcpservers skills prompts agents; do
    http_get "${GW_REG_BASE}/${kind_path}?namespace=default" ${auth[@]+"${auth[@]}"}
    expect_eq "GET /v0/${kind_path} list status" 200 "${RESP_STATUS}"
  done
  local want_mcp=("gateway-fetch-mcp") want_skill=() want_prompt=() want_agent=("external-echo-agent")
  for ((i = 1; i <= FLEET_MCP; i++)); do want_mcp+=("gateway-fetch-mcp-${i}"); done
  for ((i = 1; i <= FLEET_SKILLS; i++)); do want_skill+=("fleet-skill-${i}"); done
  for ((i = 1; i <= FLEET_PROMPTS; i++)); do want_prompt+=("fleet-prompt-${i}"); done
  local want_mcp_json want_skill_json want_prompt_json want_agent_json
  want_mcp_json="[$(printf '"%s",' "${want_mcp[@]}" | sed 's/,$//')]"
  want_skill_json="[$(printf '"%s",' "${want_skill[@]}" | sed 's/,$//')]"
  want_prompt_json="[$(printf '"%s",' "${want_prompt[@]}" | sed 's/,$//')]"
  want_agent_json="[$(printf '"%s",' "${want_agent[@]}" | sed 's/,$//')]"
  http_get "${GW_REG_BASE}/mcpservers?namespace=default" ${auth[@]+"${auth[@]}"}
  expect_eq "catalog lists the gateway and fleet MCP servers" "true" \
    "$(jq -r --argjson want "${want_mcp_json}" '[.items[]?.metadata.name] as $l | ($want - $l) == []' <<<"${RESP_BODY}")"
  http_get "${GW_REG_BASE}/skills" ${auth[@]+"${auth[@]}"}
  expect_eq "catalog lists the fleet skills" "true" \
    "$(jq -r --argjson want "${want_skill_json}" '[.items[]?.metadata.name] as $l | ($want - $l) == []' <<<"${RESP_BODY}")"
  http_get "${GW_REG_BASE}/prompts" ${auth[@]+"${auth[@]}"}
  expect_eq "catalog lists the fleet prompts" "true" \
    "$(jq -r --argjson want "${want_prompt_json}" '[.items[]?.metadata.name] as $l | ($want - $l) == []' <<<"${RESP_BODY}")"
  http_get "${GW_REG_BASE}/agents" ${auth[@]+"${auth[@]}"}
  expect_eq "catalog lists the external agent record" "true" \
    "$(jq -r --argjson want "${want_agent_json}" '[.items[]?.metadata.name] as $l | ($want - $l) == []' <<<"${RESP_BODY}")"
  for kind_path in skills prompts agents; do
    http_get "${GW_REG_BASE}/${kind_path}/does-not-exist" ${auth[@]+"${auth[@]}"}
    expect_eq "unknown /v0/${kind_path} entry returns 404" 404 "${RESP_STATUS}"
  done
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
  step_oidc
  step_registry
  step_register
  step_discover
  step_invoke
  step_negative
  step_secure
  step_secure_ratelimit
  step_open_route_after_policies
  step_fleet_apply
  step_fleet_register
  step_fleet_invoke
  step_external_agent
  step_catalog
  if [[ "${profile}" == "kagent" ]]; then
    # shellcheck source=../scripts/fleet.sh
    source "${REPO_ROOT}/scripts/fleet.sh"
    # shellcheck source=../profiles/kagent/e2e.sh
    source "${REPO_ROOT}/profiles/kagent/e2e.sh"
    kagent_steps
  fi
  printf '\nE2E PASSED: %d checks, 0 failed (profile %s)\n' "${CHECKS}" "${profile}"
}

main "$@"

