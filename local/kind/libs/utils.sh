#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# utils.sh
#
# Common utility functions for the local kind cluster setup scripts.
# -----------------------------------------------------------------------------

# Import common functions and variables
source "$DIR/libs/common.sh"

# Returns all running kind clusters managed by this setup
get_kind_clusters() {
  kind get clusters 2>/dev/null \
    | grep -E "^(management|development)$" || true
}

# Returns tenant (non-management) clusters
get_kind_tenant_clusters() {
  get_kind_clusters | grep -v "^${MANAGEMENT_CLUSTER}$" || true
}

# Returns the Docker bridge gateway IP for the kind network (IPv4 only).
get_kind_gateway() {
  docker network inspect kind \
    --format '{{range .IPAM.Config}}{{.Gateway}}{{"\n"}}{{end}}' 2>/dev/null \
    | grep -v ':' \
    | head -1
}

# Returns the IPv4 CIDR of the kind Docker network (e.g. "192.168.211.64/27").
get_kind_cidr() {
  docker network inspect kind \
    --format '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2>/dev/null \
    | grep -v ':' \
    | head -1
}

# Returns the LoadBalancer IP pool range for a given cluster (as "start-end").
# Pools are carved from the upper end of the kind CIDR to avoid collisions
# with the gateway and node IPs which are allocated from the lower end.
# Provider-neutral: consumed by whichever LB is installed (Cilium here).
# Usage: get_lb_pool management
#        get_lb_pool development
get_lb_pool() {
  local cluster=$1
  local cidr
  cidr="$(get_kind_cidr)"

  python3 - "$cidr" "$cluster" "$LB_MGMT_POOL_SIZE" "$LB_WL_POOL_SIZE" <<'EOF'
import sys, ipaddress
cidr, cluster, mgmt_size, wl_size = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
hosts = list(ipaddress.IPv4Network(cidr, strict=False).hosts())
if cluster == "management":
    pool = hosts[-mgmt_size:]
elif cluster == "development":
    pool = hosts[-(mgmt_size + wl_size):-mgmt_size]
else:
    sys.exit(f"Unknown cluster: {cluster}")
print(f"{pool[0]}-{pool[-1]}")
EOF
}

# Returns the Docker bridge IP of the management cluster node.
# With hostNetwork=true on the PowerDNS pod, it binds to this IP.
# Reachable from pods in both clusters (via CNI → node → Docker bridge)
# and from the host (via Docker bridge directly).
get_management_node_ip() {
  docker inspect management-control-plane \
    --format '{{.NetworkSettings.Networks.kind.IPAddress}}' 2>/dev/null
}

# Returns the Docker bridge IP of a cluster's control-plane node.
# Used as k8sServiceHost for Cilium's kube-proxy replacement: without kube-proxy
# the agent needs a direct address for the API server (it can't yet resolve the
# in-cluster kubernetes Service). kind names the container "<cluster>-control-plane".
get_control_plane_ip() {
  local cluster=$1
  docker inspect "${cluster}-control-plane" \
    --format '{{.NetworkSettings.Networks.kind.IPAddress}}' 2>/dev/null
}

# Returns the IP where PowerDNS port 53 is reachable by all consumers.
get_powerdns_ip() {
  get_management_node_ip
}

# Creates the shared cluster CA once and reuses it across cluster rebuilds.
# Both clusters mount it as their kubeadm CA, so a pod's default service account
# ca.crt trusts the other cluster's API server. Never share the sa.key.
ensure_cluster_ca() {
  if [ -s "$CLUSTER_CA_DIR/ca.crt" ] && [ -s "$CLUSTER_CA_DIR/ca.key" ]; then
    return
  fi

  log "Generating shared cluster CA in $CLUSTER_CA_DIR..."
  mkdir -p "$CLUSTER_CA_DIR"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -subj "/CN=kubernetes" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign" \
    -keyout "$CLUSTER_CA_DIR/ca.key" -out "$CLUSTER_CA_DIR/ca.crt" 2>/dev/null
  chmod 600 "$CLUSTER_CA_DIR/ca.key"
  chmod 644 "$CLUSTER_CA_DIR/ca.crt"
  ok "Cluster CA generated"
}

# Creates a cluster's ServiceAccount signing key pair once and reuses it across cluster rebuilds, so the
# keys published by publish-oidc.sh stay valid. kubeadm reuses sa.key/sa.pub found in /etc/kubernetes/pki.
# Delete the directory and re-publish to rotate.
ensure_sa_keys() {
  local cluster=$1
  local dir="$CLUSTER_CA_DIR/$cluster"
  if [ -s "$dir/sa.key" ] && [ -s "$dir/sa.pub" ]; then
    return
  fi

  log "Generating ServiceAccount signing key for $cluster in $dir..."
  mkdir -p "$dir"
  openssl genrsa -out "$dir/sa.key" 2048 2>/dev/null
  openssl rsa -in "$dir/sa.key" -pubout -out "$dir/sa.pub" 2>/dev/null
  chmod 600 "$dir/sa.key"
  chmod 644 "$dir/sa.pub"
  warn "New signing key for $cluster: run publish-oidc.sh and push gh-pages, or Entra ID rejects its tokens"
}

# Returns the ServiceAccount token issuer (`iss`) of a kind cluster.
sa_issuer() {
  local cluster=$1
  if [ "$cluster" = "$WORKLOAD_CLUSTER" ]; then
    echo "$DEVELOPMENT_SA_ISSUER"
  else
    echo "$MANAGEMENT_SA_ISSUER"
  fi
}

# Returns the API server URL of a kind cluster. It serves the same keys as the published issuer at
# /openid/v1/jwks, reachable from both clusters through CoreDNS.
cluster_api_url() {
  local cluster=$1
  if [ "$cluster" = "$WORKLOAD_CLUSTER" ]; then
    echo "$DEVELOPMENT_API_URL"
  else
    echo "$MANAGEMENT_API_URL"
  fi
}

# Returns the kubeconfig context name for a kind cluster
kind_context() {
  local cluster=$1
  echo "kind-${cluster}"
}

# Fetches a chart's dependencies as pinned by Chart.lock. Helm needs each
# dependency repo registered locally, so missing ones are added first.
helm_deps_build() {
  local chart=$1
  [[ -f "$chart/Chart.lock" ]] || return 0

  local url known
  while IFS= read -r url; do
    [[ "$url" == http* ]] || continue
    known=$(helm repo list -o json 2>/dev/null || echo '[]')
    if ! jq -e --arg u "${url%/}" 'any(.[]; (.url | rtrimstr("/")) == $u)' <<<"$known" >/dev/null; then
      helm repo add "dep-$(printf '%s' "${url%/}" | sha256sum | cut -c1-8)" "$url" >/dev/null
    fi
  done < <(sed -n 's/^ *repository: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' "$chart/Chart.yaml")

  helm dependency build "$chart" >/dev/null
}
