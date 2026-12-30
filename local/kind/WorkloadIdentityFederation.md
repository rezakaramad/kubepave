# ServiceAccount issuers on GitHub Pages (workload identity federation)

Crossplane's provider-azuread signs in to Entra ID with its Kubernetes ServiceAccount token. There is no client
secret anywhere: not in Entra, `pass`, OpenBao or the clusters. Entra trusts the token because each kind cluster
publishes its public signing keys on GitHub Pages, and a federated identity credential on the Crossplane app
names that cluster as a trusted issuer.

This page explains how that is set up and how to operate it.

## How it works

```mermaid
sequenceDiagram
    participant Pod as provider-azuread pod (kind)
    participant API as kube-apiserver (kind)
    participant Entra as Entra ID
    participant Pages as GitHub Pages (gh-pages branch)
    API->>Pod: projected ServiceAccount token (aud api://AzureADTokenExchange), signed with sa.key
    Pod->>Entra: client_assertion = token, client_id = Crossplane app (outbound only)
    Entra->>Pages: GET <issuer>/.well-known/openid-configuration, then the JWKS
    Entra->>Entra: verify signature, then match iss, sub, aud against the federated credential
    Entra-->>Pod: Microsoft Graph access token
```

1. kube-apiserver signs the ServiceAccount token with the cluster's private key (`sa.key`) and puts the cluster's
   issuer URL in the `iss` claim.
2. The provider sends the token to Entra instead of a client secret.
3. Entra downloads the issuer's discovery document and public keys (JWKS) from the public internet, checks the
   signature, and accepts the token only if `iss`, `sub` and `aud` match a federated identity credential on the app.

**Entra never connects to the laptop or the API servers.** All it needs are two static files at a public HTTPS URL
with a publicly trusted certificate. The kind API servers (`https://api.<env>.k8s.rezakara.demo:6443`) are private
and use the local CA, so the files are hosted on GitHub Pages instead.

## The pieces

| Piece | Where | What it does |
|---|---|---|
| Signing key pair | `kind-configs/.crt/<cluster>/sa.{key,pub}` (gitignored) | One per cluster. Generated once by `ensure_sa_keys` in `libs/utils.sh` and reused on every rebuild. |
| kind config | `kind-configs/{management,development}.yaml` | Mounts `sa.key`/`sa.pub` into `/etc/kubernetes/pki` (kubeadm reuses them) and sets `service-account-issuer` and `service-account-jwks-uri` to the Pages URLs. |
| Issuer variables | `libs/common.sh` | `OIDC_PAGES_URL`, `MANAGEMENT_SA_ISSUER`, `DEVELOPMENT_SA_ISSUER`, plus the API server URLs (`*_API_URL`) for in-cluster consumers. |
| Publish script | `publish-oidc.sh` | Writes each cluster's discovery document and JWKS from its `sa.pub` into a checkout of the `gh-pages` branch. |
| GitHub Pages | `gh-pages` branch of `rezakaramad/kubepave` | Serves the files. Protected by rulesets. |
| Federated credentials | `azure/entraid-apps.tf` | `azuread_application_federated_identity_credential.crossplane["management"\|"development"]` on the Crossplane app. |
| Provider wiring | `kubernetes/charts/crossplane/templates/provider-entraid/` | Runs the provider as `azuread-provider` with the token mounted, and points the `azuread` ClusterProviderConfig at it. |

### Issuers

| Cluster | Issuer (`iss`) | Discovery document |
|---|---|---|
| management | `https://rezakaramad.github.io/kubepave/management` | `…/management/.well-known/openid-configuration` |
| development | `https://rezakaramad.github.io/kubepave/development` | `…/development/.well-known/openid-configuration` |

The issuers must differ: consumers that trust both clusters pick the right keys by `iss`.

## GitHub Pages

Pages serves the `gh-pages` branch of kubepave from its root. The branch is an orphan branch (no shared history
with `main`) that holds only:

```
.nojekyll
management/.well-known/openid-configuration
management/openid/v1/jwks
development/.well-known/openid-configuration
development/openid/v1/jwks
```

- **`.nojekyll`** turns off Jekyll, which Pages otherwise runs on every branch. Jekyll skips files and folders whose
  names start with `.` or `_`, so without it `.well-known/` would not be published and Entra would get a 404.
- Pages serves the extensionless files as `application/octet-stream`. Entra accepts that (tested before the
  migration).
- The repository must be public: Entra fetches the files without signing in.

### Discovery document

```json
{
  "issuer": "https://rezakaramad.github.io/kubepave/management",
  "jwks_uri": "https://rezakaramad.github.io/kubepave/management/openid/v1/jwks",
  "response_types_supported": ["id_token"],
  "subject_types_supported": ["public"],
  "id_token_signing_alg_values_supported": ["RS256"]
}
```

`issuer` must equal the URL it is served under, and the token's `iss`.

### JWKS

One RSA public key per cluster: modulus `n`, exponent `e`, `alg: RS256`, `use: sig`, and a key ID (`kid`).
`publish-oidc.sh` computes the `kid` the way kube-apiserver does, `base64url(sha256(PKIX DER of the public key))`,
so it matches the `kid` in the header of every token the cluster signs. Entra uses it to pick the key.

### Protection

Whoever can change these files can publish their own key and sign tokens that Entra accepts as Crossplane. Write
access to `gh-pages` is therefore as sensitive as the old client secret. Two rulesets protect the branch:

| Ruleset | Rules | Bypass |
|---|---|---|
| `gh-pages-protect` | no deletion, no force push | none |
| `gh-pages-restrict-updates` | no updates (pushes) | repository admins |

They are separate because a bypass applies to every rule in a ruleset; with one ruleset the admin bypass would also
skip the force-push block. A push by the admin shows `Bypassed rule violations for refs/heads/gh-pages`, which is
expected.

The issuer uses the `github.io` URL, not a custom domain, so a lapsed domain cannot be taken over. Review new
workflows, GitHub Apps and collaborators on kubepave with the branch in mind: anything that can push to it can
impersonate the clusters to Entra.

The JWKS holds only public keys, so publishing them is safe. The private `sa.key` never leaves the laptop and the
kind nodes. Old keys stay in Git history; that is harmless, because Entra only trusts what is currently published.

## Entra ID

`azure/entraid-apps.tf` adds one federated identity credential per cluster to the Crossplane app:

| Field | Value | Meaning |
|---|---|---|
| `issuer` | `https://rezakaramad.github.io/kubepave/<cluster>` | Who signed the token. Entra reads the keys from here. |
| `subject` | `system:serviceaccount:crossplane-system:azuread-provider` | Which identity in that cluster (the token's `sub`). |
| `audiences` | `api://AzureADTokenExchange` | Who the token is meant for (the token's `aud`). |

All three must match, so only that one ServiceAccount in those two clusters can act as Crossplane. The app has no
password (`azuread_application_password.crossplane` was removed).

## Crossplane

In the crossplane chart (`templates/provider-entraid/`):

- **`runtime-config.yaml`**: the DeploymentRuntimeConfig `provider-azuread` runs the provider pod as the
  ServiceAccount `azuread-provider` (the federated credential's subject) and mounts a projected token with audience
  `api://AzureADTokenExchange` at `/var/run/secrets/tokens/azure-token`. The kubelet refreshes it before it expires
  (1h).
- **`provider-azuread.yaml`**: `runtimeConfigRef: provider-azuread`. Without it the runtime config is not used and the
  pod runs as an auto-named ServiceAccount.
- **`provider-config.yaml`**: the `azuread` ClusterProviderConfig uses `credentials.source: OIDCTokenFile` with
  `tenantID`, `clientID` (from `entraIdProvider.auth` in `values-local-<cluster>.yaml`) and `oidcTokenFilePath`.

## In-cluster consumers

Changing the issuer changes `iss` in every ServiceAccount token, so everything that validates these tokens pins
the new issuer. Most of them still read the keys from the API servers, so they need no internet access:

| Consumer | Pins issuer | Reads keys from |
|---|---|---|
| OpenBao `jwt-management`, `jwt-development`, `jwt-development-tenants` (`setup-openbao.sh`) | Pages URL (`bound_issuer`) | API server `/openid/v1/jwks` |
| Kafka `tls` and `external` listeners | Pages URL | API server `/openid/v1/jwks` |
| SeaweedFS STS | Pages URL | API server `/openid/v1/jwks` |
| otel-gateway (`oidc` extension) | Pages URL | GitHub Pages, by discovery |
| Entra ID (Crossplane app) | Pages URL | GitHub Pages |
| Entra ID (apps from an `XAppRegistration` with `serviceAccountName`, e.g. tenant Grafana's oauth2-proxy) | Pages URL (`clusterIssuerURL` in the composition input) | GitHub Pages |

- The API servers serve the same keys as Pages, because they sign with the same `sa.key`.
- otel-gateway's `oidcauthextension` v0.163.0 has no `jwks_url`, so it uses discovery from Pages and needs internet
  access at startup. It has no `issuer_ca_path`: that setting replaces the system CAs instead of adding to them.
- The Argo CD cluster registration (`setup-secrets.sh`) uses `cluster_api_url`, not the issuer: the issuer is no
  longer the API server.

## Operations

### First setup, or after rotating a key

```fish
git worktree add /tmp/kubepave-pages gh-pages
./publish-oidc.sh /tmp/kubepave-pages
git -C /tmp/kubepave-pages add management development
git -C /tmp/kubepave-pages commit -m "feat(pages): publish kind cluster OIDC issuers"
git -C /tmp/kubepave-pages push origin gh-pages
git worktree remove /tmp/kubepave-pages
```

`publish-oidc.sh` creates any missing key pair, so it can run before the clusters exist. Publish before
`kind create cluster` and Entra trusts the cluster from its first token. Pages takes about a minute to rebuild.

### Rebuilding clusters

Nothing to do. `setup-clusters.sh` calls `ensure_sa_keys`, which reuses the existing keys, so the published JWKS
stays valid. If it generates a new key it warns:
`New signing key for <cluster>: run publish-oidc.sh and push gh-pages, or Entra ID rejects its tokens`.

### Rotating a cluster's key

Kubernetes never rotates `sa.key` on its own. For this local setup, rotate by rebuilding:

1. `rm -r kind-configs/.crt/<cluster>`
2. Publish (see above) and push `gh-pages`.
3. Recreate the cluster.

Every pod gets new tokens at startup, so no overlap period is needed. Entra may cache the old JWKS for a while
after a change; allow some time before testing. Rotate on a schedule (for example yearly) or immediately if
`sa.key` may have leaked.

### Adding a cluster

1. Give it its own issuer under `OIDC_PAGES_URL` in `libs/common.sh` and its kind config, and mount its own
   `sa.key`/`sa.pub`.
2. Publish its files.
3. Add it to the `for_each` set of `azuread_application_federated_identity_credential.crossplane` and apply.
   An app can have at most 20 federated credentials.
4. Set `entraIdProvider.auth.tenantID`/`clientID` in its crossplane values file.

## Verification

```fish
# The published issuer and key
curl -s https://rezakaramad.github.io/kubepave/management/.well-known/openid-configuration | jq .issuer
curl -s https://rezakaramad.github.io/kubepave/management/openid/v1/jwks | jq -r '.keys[0].kid'

# The cluster signs with the same issuer and key
kubectl --context kind-management create token default | cut -d. -f1 | base64 -d 2>/dev/null | jq -r .kid
kubectl --context kind-management create token default | cut -d. -f2 | base64 -d 2>/dev/null | jq -r .iss

# Entra side
az ad app federated-credential list --id <crossplane client id> --query '[].{name:name,issuer:issuer}' -o table
az ad app show --id <crossplane client id> --query '{passwords:length(passwordCredentials)}'

# The provider runs as the trusted ServiceAccount
kubectl --context kind-management -n crossplane-system get pods -l pkg.crossplane.io/provider=provider-azuread \
  -o custom-columns=NAME:.metadata.name,SA:.spec.serviceAccountName
```

The `kid` and `iss` from the cluster must equal the published ones. A real end-to-end test is to create and delete
a throwaway azuread `Application` MR (with the Crossplane service principal as owner) through the `azuread`
ClusterProviderConfig.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `AADSTS700211: No matching federated identity record found for presented assertion issuer` | The cluster's `iss` differs from the federated credential's issuer. Compare the token's `iss` with `az ad app federated-credential list`. |
| `AADSTS700213: No matching federated identity record found for presented assertion subject` | The provider does not run as `azuread-provider`: check `runtimeConfigRef` on the Provider. |
| `AADSTS700212: No matching federated identity record found for presented assertion audience` | The mounted token has the wrong audience: check the projected volume in `runtime-config.yaml`. |
| Signature validation error from Entra | The published JWKS does not match the cluster's `sa.key` (new key not published, or Pages not rebuilt yet). Compare the `kid`s. |
| Pages returns 404 for `.well-known/...` | `.nojekyll` is missing on `gh-pages`. |
| OpenBao logins, Kafka or SeaweedFS reject tokens after an issuer change | They pin the old issuer. Re-run `setup-openbao.sh`; check the chart values. |
| otel-gateway does not start | It cannot reach GitHub Pages (no internet). |
