#!/usr/bin/env bash
set -euo pipefail

#-----------------------------------------------------------------------------
# setup-tenants.sh
#
# Tear down the tenants in the management cluster.
# 'destroy' deletes every tenant (XTenant) and waits until the external objects
# Crossplane created for them (GitHub repositories, Entra ID groups) are really
# gone. Run it before destroying the kind clusters, otherwise those objects are
# orphaned.
#
# The 'tenants' Argo CD app is paused first, otherwise it re-creates the
# tenants from Git. The tenant definitions in Git are not touched.
# It exits non-zero on timeout so the caller does not go on to destroy the clusters.
#-----------------------------------------------------------------------------

# Set the script directory to the current file's directory
DIR="$(cd "$(dirname "$0")" && pwd)"

# Import common functions and variables
source "$DIR/libs/common.sh"
source "$DIR/libs/utils.sh"

# Get the kube context for the management cluster
MGMT_CONTEXT="$(kind_context "$MANAGEMENT_CLUSTER")"

# How long to wait for each kind of external object to be deleted
TIMEOUT="${TENANT_DELETE_TIMEOUT:-600s}"

# Tenant composite resource and the Argo CD app that creates it from Git.
# The Argo kind is fully qualified, because a bare 'applications' also matches
# the azuread Application kind.
XTENANT_CRD="xtenants.idp.rezakara.demo"
ARGO_APPS="applications.argoproj.io"
TENANTS_APP="tenants"

# External objects that must be deleted before the clusters go away.
# Crossplane only removes these once the GitHub/Entra ID delete has succeeded.
EXTERNAL_KINDS=(
  repositories.repo.github.m.upbound.io
  groups.groups.azuread.m.upbound.io
)


# -----------------------------------------------------------------------------
# Stop Argo CD from re-creating the tenants from Git.
# -----------------------------------------------------------------------------
pause_tenants_sync() {
  log "Pausing Argo CD auto-sync of the '$TENANTS_APP' app..."
  kubectl --context "$MGMT_CONTEXT" -n "$ARGOCD_NAMESPACE" patch "$ARGO_APPS" "$TENANTS_APP" \
    --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null 2>&1 \
    || warn "App '$TENANTS_APP' not found, assuming nothing re-creates tenants"
}

# -----------------------------------------------------------------------------
# Wait until every resource of the given kind is gone.
# Skips kinds that are not installed or have no resources left.
# -----------------------------------------------------------------------------
wait_for_deleted() {
  # Function arguments:
  #   $1: resource kind (fully qualified)
  #   $2: "cluster" for cluster-scoped kinds, anything else for namespaced ones
  local kind=$1
  local ns_args=(--all-namespaces)
  [ "$2" = "cluster" ] && ns_args=()

  local remaining
  remaining=$(kubectl --context "$MGMT_CONTEXT" get "$kind" "${ns_args[@]}" -o name 2>/dev/null || true)
  if [ -z "$remaining" ]; then
    ok "  $kind gone"
    return 0
  fi

  if ! kubectl --context "$MGMT_CONTEXT" wait --for=delete "$kind" --all "${ns_args[@]}" --timeout="$TIMEOUT" >/dev/null; then
    err "Timed out waiting for $kind to be deleted. Not destroying the clusters."
    err "Inspect: kubectl --context $MGMT_CONTEXT get $kind ${ns_args[*]}"
    return 1
  fi
  ok "  $kind gone"
}

# -----------------------------------------------------------------------------
# Delete all tenants and wait for their GitHub/Entra ID resources to be gone.
# -----------------------------------------------------------------------------
destroy() {
  if ! kind get clusters 2>/dev/null | grep -qx "$MANAGEMENT_CLUSTER"; then
    warn "Cluster '$MANAGEMENT_CLUSTER' does not exist, no tenants to delete"
    return 0
  fi

  if ! kubectl --context "$MGMT_CONTEXT" get "$XTENANT_CRD" >/dev/null 2>&1; then
    warn "XTenant API not available in '$MGMT_CONTEXT', skipping tenant deletion"
    return 0
  fi

  local tenants
  tenants=$(kubectl --context "$MGMT_CONTEXT" get "$XTENANT_CRD" -o name)
  if [ -z "$tenants" ]; then
    ok "No tenants found"
    return 0
  fi

  pause_tenants_sync

  log "Deleting tenants:"
  echo "$tenants" | sed 's/^/     /'
  kubectl --context "$MGMT_CONTEXT" delete "$XTENANT_CRD" --all --wait=false >/dev/null

  log "Waiting for tenants and their GitHub/Entra ID resources to be deleted (timeout $TIMEOUT)..."
  wait_for_deleted "$XTENANT_CRD" cluster
  for kind in "${EXTERNAL_KINDS[@]}"; do
    wait_for_deleted "$kind" namespaced
  done

  ok "All tenants and their external resources are deleted"
}


# -----------------------------------------------------------------------------
# Main script entry point: parse command-line arguments
# and execute the appropriate function
# -----------------------------------------------------------------------------
case "${1:-destroy}" in
  destroy) destroy ;;
  *)
    echo "Usage: $0 [destroy]"
    exit 1
    ;;
esac
