#!/usr/bin/env bash
set -euo pipefail

#-----------------------------------------------------------------------------
# setup-tenants.sh
#
# Tear down the tenants.
# 'destroy' deletes every tenant (XTenant) and waits until the external objects
# Crossplane created for them (GitHub repositories, Entra ID groups and apps) are really
# gone. Run it before destroying the kind clusters, otherwise those objects are
# orphaned.
#
# The 'tenants' Argo CD app is paused first, otherwise it re-creates the
# tenants from Git. The tenant definitions in Git are not touched.
# Apps that tenants deployed to the development cluster are not pruned when their
# tenant goes, so their XAppRegistrations (Entra ID apps) are deleted explicitly.
# It exits non-zero on timeout so the caller does not go on to destroy the clusters.
#-----------------------------------------------------------------------------

# Set the script directory to the current file's directory
DIR="$(cd "$(dirname "$0")" && pwd)"

# Import common functions and variables
source "$DIR/libs/common.sh"
source "$DIR/libs/utils.sh"

# Get the kube contexts
MGMT_CONTEXT="$(kind_context "$MANAGEMENT_CLUSTER")"
DEV_CONTEXT="$(kind_context "$WORKLOAD_CLUSTER")"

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

# Entra ID app registrations (XAppRegistration) and the Entra ID app objects behind them.
# On management, tenant ones carry the tenant label; Crossplane labels each composed
# resource with its XR's name.
XAPPREGISTRATION_CRD="xappregistrations.idp.rezakara.demo"
ENTRA_APP_KIND="applications.applications.azuread.m.upbound.io"
TENANT_LABEL="platform.rezakara.demo/tenant"
COMPOSITE_LABEL="crossplane.io/composite"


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
  #   $3: kube context (default: management)
  local kind=$1
  local context=${3:-$MGMT_CONTEXT}
  local ns_args=(--all-namespaces)
  [ "$2" = "cluster" ] && ns_args=()

  local remaining
  remaining=$(kubectl --context "$context" get "$kind" "${ns_args[@]}" -o name 2>/dev/null || true)
  if [ -z "$remaining" ]; then
    ok "  $kind gone ($context)"
    return 0
  fi

  if ! kubectl --context "$context" wait --for=delete "$kind" --all "${ns_args[@]}" --timeout="$TIMEOUT" >/dev/null; then
    err "Timed out waiting for $kind to be deleted. Not destroying the clusters."
    err "Inspect: kubectl --context $context get $kind ${ns_args[*]}"
    return 1
  fi
  ok "  $kind gone ($context)"
}

# -----------------------------------------------------------------------------
# Print "<namespace> <name>" of the management XAppRegistrations of the given tenants.
# -----------------------------------------------------------------------------
tenant_app_registrations() {
  # Function arguments:
  #   $@: tenant names
  local selector
  selector="$TENANT_LABEL in ($(IFS=,; echo "$*"))"
  kubectl --context "$MGMT_CONTEXT" get "$XAPPREGISTRATION_CRD" -A -l "$selector" \
    -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Wait until the Entra ID apps of the given XAppRegistrations are gone.
# XRs are deleted without waiting for what they compose, so wait for the apps themselves.
# -----------------------------------------------------------------------------
wait_for_entra_apps_deleted() {
  # Function arguments:
  #   $1: "<namespace> <name>" lines, one per XAppRegistration
  local ns name
  while read -r ns name; do
    [ -n "$name" ] || continue
    if ! kubectl --context "$MGMT_CONTEXT" -n "$ns" wait --for=delete "$ENTRA_APP_KIND" \
        -l "$COMPOSITE_LABEL=$name" --timeout="$TIMEOUT" >/dev/null 2>&1; then
      # 'wait' fails when nothing matches; only a remaining app is a timeout.
      if [ -n "$(kubectl --context "$MGMT_CONTEXT" -n "$ns" get "$ENTRA_APP_KIND" -l "$COMPOSITE_LABEL=$name" -o name 2>/dev/null)" ]; then
        err "Timed out waiting for the Entra ID app of $ns/$name. Not destroying the clusters."
        return 1
      fi
    fi
    ok "  Entra ID app of $ns/$name gone"
  done <<< "$1"
}
# for their Entra ID apps to be gone.
# -----------------------------------------------------------------------------
destroy_development_app_registrations() {
  if ! kind get clusters 2>/dev/null | grep -qx "$WORKLOAD_CLUSTER"; then
    return 0
  fi
  if ! kubectl --context "$DEV_CONTEXT" get "$XAPPREGISTRATION_CRD" -A >/dev/null 2>&1; then
    warn "XAppRegistration API not available in '$DEV_CONTEXT', skipping"
    return 0
  fi

  log "Deleting XAppRegistrations on $WORKLOAD_CLUSTER..."
  kubectl --context "$DEV_CONTEXT" delete "$XAPPREGISTRATION_CRD" --all -A --wait=false >/dev/null
  wait_for_deleted "$XAPPREGISTRATION_CRD" namespaced "$DEV_CONTEXT"
  wait_for_deleted "$ENTRA_APP_KIND" namespaced "$DEV_CONTEXT"
}

# -----------------------------------------------------------------------------
# Delete all tenants and wait for their GitHub/Entra ID resources to be gone.
# -----------------------------------------------------------------------------
destroy_tenants() {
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

  # Collected before the tenants go, because their XAppRegistrations are deleted with them.
  local app_registrations
  app_registrations=$(tenant_app_registrations $(echo "$tenants" | sed 's|.*/||'))

  log "Deleting tenants:"
  echo "$tenants" | sed 's/^/     /'
  kubectl --context "$MGMT_CONTEXT" delete "$XTENANT_CRD" --all --wait=false >/dev/null

  log "Waiting for tenants and their GitHub/Entra ID resources to be deleted (timeout $TIMEOUT)..."
  wait_for_deleted "$XTENANT_CRD" cluster
  for kind in "${EXTERNAL_KINDS[@]}"; do
    wait_for_deleted "$kind" namespaced
  done
  wait_for_entra_apps_deleted "$app_registrations"

  ok "All tenants and their external resources are deleted"
}

# -----------------------------------------------------------------------------
# Delete the tenants, then the Entra ID apps tenants created on the development cluster.
# -----------------------------------------------------------------------------
destroy() {
  destroy_tenants
  destroy_development_app_registrations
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
