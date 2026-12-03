#!/usr/bin/env bash
# Delete the agw-registry Kind cluster. Idempotent: does nothing when the cluster is absent.
# Usage: scripts/down.sh
set -euo pipefail
export MSYS_NO_PATHCONV=1
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if cluster_exists; then
  log "Deleting Kind cluster ${CLUSTER_NAME}"
  kind delete cluster --name "${CLUSTER_NAME}"
else
  log "Kind cluster ${CLUSTER_NAME} does not exist; nothing to delete"
fi
