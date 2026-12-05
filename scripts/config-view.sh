#!/usr/bin/env bash
# config-view: generate an HTML companion page for the agentgateway admin UI — every lab
# AgentgatewayBackend, AgentgatewayPolicy, HTTPRoute, the Gateway, and the registry-owned
# deployments, rendered as YAML from the live cluster, grouped and collapsible. Open the generated
# file (config-view.html in the repo root, git-ignored) next to http://localhost:15000/ui/.
# Usage: scripts/config-view.sh   (regenerates the page; safe to re-run at any time)
set -euo pipefail
export MSYS_NO_PATHCONV=1
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OUT="${REPO_ROOT}/config-view.html"
GENERATED_AT="$(date '+%Y-%m-%d %H:%M:%S')"

# section <title> <resource-kind...>: render one collapsible group of YAML documents.
section() {
  local title="$1"
  shift
  printf '<details open><summary>%s</summary>\n' "${title}"
  local kind ns name
  for kind in "$@"; do
    while IFS=$'\t' read -r ns name; do
      [[ -n "${ns}" && -n "${name}" ]] || continue
      printf '<details><summary><code>%s</code> / <code>%s</code></summary>\n<pre><code>' "${ns}" "${name}"
      kc -n "${ns}" get "${kind}" "${name}" -o yaml | sed \
        -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
      printf '</code></pre>\n</details>\n'
    done < <(kc get "${kind}" -A --no-headers 2>/dev/null | awk '{print $1 "\t" $2}')
  done
  printf '</details>\n'
}

{
  printf '<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n'
  printf '<title>agw-registry — K8s config companion</title>\n'
  printf '<style>body{font-family:system-ui,sans-serif;margin:1.5em;max-width:1400px}'
  printf 'summary{cursor:pointer;font-weight:600;padding:.35em 0}'
  printf 'details[open] > summary{border-bottom:1px solid #ddd}'
  printf 'pre{background:#f6f6f6;border:1px solid #ddd;padding:.7em;overflow:auto;font-size:12px;max-height:60vh}'
  printf 'code{font-family:ui-monospace,Consolas,monospace}</style>\n'
  printf '</head>\n<body>\n'
  printf '<h1>agw-registry — K8s config companion</h1>\n'
  printf '<p>Generated %s from context <code>%s</code>. Open the agentgateway admin UI at <a href="http://localhost:15000/ui/">http://localhost:15000/ui/</a> side by side — the UI shows the rendered runtime dump; this page shows the Kubernetes resources that produced it.</p>\n' "${GENERATED_AT}" "${KUBE_CONTEXT}"
  printf '<input id="f" type="search" placeholder="filter by name…" style="padding:.4em;width:30em"><p></p>\n'
  section "Gateway (AgentgatewayParameters, Gateway)" "gateway.gateway.networking.k8s.io" "agentgatewayparameters.agentgateway.dev"
  section "AgentgatewayBackend" "agentgatewaybackend.agentgateway.dev"
  section "AgentgatewayPolicy" "agentgatewaypolicy.agentgateway.dev"
  section "HTTPRoute" "httproute.gateway.networking.k8s.io"
  section "ModelConfig / RemoteMCPServer / Agent (kagent)" "modelconfig.kagent.dev" "remotemcpserver.kagent.dev" "agent.kagent.dev"
  section "MCPServer (kagent kmcp — registry-owned MCP)" "mcpserver.kagent.dev"
  section "Deployments created by the registry" "deployment.apps"
  printf '<script>\n'
  cat <<'JS'
const f = document.getElementById('f');
f.addEventListener('input', () => {
  const v = f.value.toLowerCase();
  document.querySelectorAll('body > details > details').forEach(d => {
    d.hidden = v !== '' && !d.textContent.toLowerCase().includes(v);
  });
});
JS
  printf '</script>\n</body>\n</html>\n'
} > "${OUT}"

log "Wrote ${OUT} (git-ignored). Open it next to http://localhost:15000/ui/"
