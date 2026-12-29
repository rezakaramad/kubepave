#!/usr/bin/env bash
set -euo pipefail

#-----------------------------------------------------------------------------
# publish-oidc.sh
#
# Writes each kind cluster's OIDC discovery document and public signing keys
# (JWKS) into a checkout of the kubepave gh-pages branch. GitHub Pages serves
# them at the clusters' ServiceAccount issuers, which is how Entra ID verifies
# their tokens (workload identity federation).
#
# Usage: publish-oidc.sh <gh-pages checkout>
#   e.g. git worktree add /tmp/kubepave-pages gh-pages
#        ./publish-oidc.sh /tmp/kubepave-pages
# Then commit and push gh-pages. Only public keys are written.
#-----------------------------------------------------------------------------

# Set the script directory to the current file's directory
DIR="$(cd "$(dirname "$0")" && pwd)"

# Import common functions and variables
source "$DIR/libs/common.sh"
source "$DIR/libs/utils.sh"

PAGES_DIR="${1:?Usage: $0 <gh-pages checkout>}"

if [ ! -f "$PAGES_DIR/.nojekyll" ]; then
  err "$PAGES_DIR has no .nojekyll; is it a checkout of the gh-pages branch?"
  exit 1
fi


# -----------------------------------------------------------------------------
# Write <cluster>/.well-known/openid-configuration and <cluster>/openid/v1/jwks.
# -----------------------------------------------------------------------------
publish_cluster() {
  # Function arguments:
  #   $1: cluster name (management or development)
  local cluster=$1
  local issuer pub out

  issuer="$(sa_issuer "$cluster")"
  pub="$CLUSTER_CA_DIR/$cluster/sa.pub"
  # The issuer path below the Pages site root, e.g. "management".
  out="$PAGES_DIR/${issuer#"$OIDC_PAGES_URL"/}"

  ensure_sa_keys "$cluster"

  mkdir -p "$out/.well-known" "$out/openid/v1"

  # kid is computed the way kube-apiserver does: base64url(sha256(PKIX DER of the public key)),
  # so it matches the kid in the cluster's token headers.
  python3 - "$issuer" "$out" "$pub" <<'EOF'
import base64, hashlib, json, subprocess, sys

issuer, out, pub = sys.argv[1], sys.argv[2], sys.argv[3]

def openssl(*args: str) -> bytes:
    return subprocess.run(["openssl", *args], check=True, capture_output=True).stdout

def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

der = openssl("pkey", "-pubin", "-in", pub, "-outform", "DER")
modulus_hex = openssl("rsa", "-pubin", "-in", pub, "-noout", "-modulus").decode().strip().split("=", 1)[1]

jwks = {"keys": [{
    "use": "sig",
    "kty": "RSA",
    "kid": b64url(hashlib.sha256(der).digest()),
    "alg": "RS256",
    "n": b64url(bytes.fromhex(modulus_hex)),
    "e": "AQAB",
}]}
discovery = {
    "issuer": issuer,
    "jwks_uri": f"{issuer}/openid/v1/jwks",
    "response_types_supported": ["id_token"],
    "subject_types_supported": ["public"],
    "id_token_signing_alg_values_supported": ["RS256"],
}

with open(f"{out}/.well-known/openid-configuration", "w") as f:
    json.dump(discovery, f, indent=2)
    f.write("\n")
with open(f"{out}/openid/v1/jwks", "w") as f:
    json.dump(jwks, f, indent=2)
    f.write("\n")
EOF

  ok "$cluster → $issuer"
}


for cluster in "$MANAGEMENT_CLUSTER" "$WORKLOAD_CLUSTER"; do
  publish_cluster "$cluster"
done

log "Commit and push the gh-pages branch in $PAGES_DIR to publish."
