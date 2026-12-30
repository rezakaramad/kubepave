#!/usr/bin/env bash
set -euo pipefail

#-----------------------------------------------------------------------------
# update-accessors.sh
#
# Writes the live OpenBao auth mount accessors into the crossplane values
# (openbaoProvider.oidcAccessor and openbaoProvider.tenantAccessor). Every
# cluster rebuild creates the `oidc` and `jwt-development-tenants` mounts again
# with new accessors, so run this after 'task kind:up', then commit and push.
#-----------------------------------------------------------------------------

# Set the script directory to the current file's directory
DIR="$(cd "$(dirname "$0")" && pwd)"

# Import common functions and variables
source "$DIR/libs/common.sh"
source "$DIR/libs/utils.sh"

VALUES_FILE="$CHARTS_DIR/crossplane/values-local-management.yaml"


# Print the accessor of an OpenBao auth mount, read live from the server.
live_accessor() {
  # Function arguments:
  #   $1: auth mount path without trailing slash (e.g. oidc)
  local mount=$1

  kubectl --context "$(kind_context "$MANAGEMENT_CLUSTER")" -n "$OPENBAO_NAMESPACE" \
    exec openbao-0 -- sh -c '
      export BAO_ADDR=http://127.0.0.1:8200
      export BAO_TOKEN=$(grep "Initial Root Token:" /openbao/data/init.txt | awk "{print \$4}")
      bao auth list -format=json' \
    | jq -er --arg m "$mount/" '.[$m].accessor'
}


# Set a quoted value for a key in the values file, keeping indentation and comments.
set_value() {
  # Function arguments:
  #   $1: key (e.g. oidcAccessor)
  #   $2: new value
  local key=$1 value=$2
  local current

  current=$(sed -n "s/^ *${key}: *\"\(.*\)\".*/\1/p" "$VALUES_FILE")
  if [ "$current" = "$value" ]; then
    ok "$key is up to date ($value)"
    return
  fi

  sed -i "s/^\( *${key}: *\)\".*\"/\1\"${value}\"/" "$VALUES_FILE"
  ok "$key: ${current:-<empty>} → $value"
}


set_value oidcAccessor "$(live_accessor oidc)"
set_value tenantAccessor "$(live_accessor jwt-development-tenants)"

if git -C "$REPO_ROOT" diff --quiet -- "$VALUES_FILE"; then
  ok "Nothing to commit"
else
  log "Commit and push $VALUES_FILE, then sync crossplane-management."
fi
