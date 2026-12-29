# Local kind environment

A reproducible, multi-cluster local platform running on [kind](https://kind.sigs.k8s.io/).
It mirrors the cloud setup: 

- a **management** cluster running the platform control plane (ArgoCD, OpenBao, PowerDNS, cert-manager, external-secrets, Traefik)
- and a **development** cluster whose platform components are installed by ArgoCD via
GitOps.

> For the design rationale (why kind, why PowerDNS in-cluster, the TLS chain, the
> GitOps model, and why the development cluster needs no identity seed) see
> [ARCHITECTURE.md](ARCHITECTURE.md).

---

## Prerequisites

Install and have on `PATH`:

| Tool | Purpose |
|------|---------|
| `docker` | container runtime for kind nodes |
| `kind` | cluster runtime |
| `kubectl` | cluster access |
| `helm` | chart installs |
| `argocd` CLI | ArgoCD interaction |
| `openssl`, `keytool`, `certutil` | trust store management |
| `dig` | DNS verification |
| `python3` | LB pool / JSON helpers |
| `pass` | source of GitHub App + Azure AD secrets |
| `sudo` | systemd-resolved drop-in + system trust store |

You also need the `pass` password store populated with the GitHub App and Azure AD
credentials referenced by `setup-secrets.sh`.

The host needs a higher inotify instance limit. The kind nodes share the host kernel and the limit is per user, so the root-run `node-collector` runs out of instances. Its `bearertokenauth` token watcher then fails to start (`couldn't initialize inotify: too many open files`) and its ServiceAccount token expires after an hour, after which the gateway answers 401. Set it once and persist it:

```bash
sudo sysctl fs.inotify.max_user_instances=1024
echo 'fs.inotify.max_user_instances=1024' | sudo tee /etc/sysctl.d/99-kind-inotify.conf
```

---

## Bootstrap order

Run from `systems/local/kind/`. Each step is idempotent.

```bash
./setup-clusters.sh start     # 1. create kind clusters, patch CoreDNS stub
./setup-cilium.sh install     # 2. Cilium CNI + LoadBalancer pools (both clusters)
./install-gateway-api.sh      # 3. Gateway API CRDs (both clusters) — required by setup-dns.sh
./setup-dns.sh start          # 4. PowerDNS (hostNetwork) + systemd-resolved drop-in
./install-charts.sh           # 5. management stack + ArgoCD + development seed
./setup-openbao.sh            # 6. configure OpenBao JWT auth for all clusters
./setup-secrets.sh            # 7. push secrets to OpenBao + register development with ArgoCD
./setup-trust.sh              # 8. distribute root CA to development + local trust stores
```

### What each step does

1. **`setup-clusters.sh start`** — creates the `management` and `development` kind
   clusters, enables promiscuous mode, and patches CoreDNS in both to forward
   `rezakara.demo` to PowerDNS. Both clusters are created with one shared cluster CA
   (generated once in `kind-configs/.crt/`, gitignored), so each cluster's service
   account CA already trusts the other's API server. Each cluster also gets its own
   ServiceAccount signing key (`kind-configs/.crt/<cluster>/sa.key`), generated once and
   reused, so its published keys stay valid across rebuilds. `destroy` tears them down;
   `status` shows state.
   - **After a new signing key** (first run, or after deleting `kind-configs/.crt/<cluster>/`
     to rotate), run `./publish-oidc.sh <gh-pages checkout>` and push `gh-pages`. Entra ID reads
     the keys from there to trust the clusters' tokens (see
     [WorkloadIdentityFederation.md](WorkloadIdentityFederation.md)).
2. **`setup-cilium.sh install`** — installs Cilium (CNI + L2 load-balancer) and
   configures a `CiliumLoadBalancerIPPool` + `CiliumL2AnnouncementPolicy` per
   cluster, carved from the upper end of the kind Docker bridge CIDR.
3. **`install-gateway-api.sh`** — installs Gateway API CRDs (`v1.4.1`) on both
   clusters. Idempotent. Required before `setup-dns.sh` (PowerDNS HTTPRoute) and
   `install-charts.sh` (Traefik Gateway).
4. **`setup-dns.sh start`** — adds PowerDNS credentials to `.platform.env` (gitignored), deploys the
   PowerDNS chart with `hostNetwork: true` in the management cluster, and writes a
   systemd-resolved drop-in so the host resolves `*.rezakara.demo` via PowerDNS.
   `reset` reverts the host DNS change.
5. **`install-charts.sh`** — the main bootstrap. Installs cert-manager,
   external-secrets, OpenBao, Traefik (TLS), external-dns (management), and ArgoCD
   (OIDC + App-of-Apps).
6. **`setup-openbao.sh`** — configures an OpenBao JWT auth backend per cluster,
   fetching each cluster's JWKS directly from its API server, so external-secrets
   can authenticate to OpenBao.
7. **`setup-secrets.sh`** — reads secrets from `pass` and writes them to OpenBao
   (GitHub Apps, Azure AD, PowerDNS, Next Insight) and registers the development
   cluster with ArgoCD (pull model) by storing its API server + token in OpenBao.
   Cluster signing keys are not copied into the clusters: in-cluster consumers read them live
   from the issuing API server (see "ServiceAccount issuers" in [ARCHITECTURE.md](ARCHITECTURE.md)).
8. **`setup-trust.sh`** — copies the root CA Secret from the management cluster
   to the development cluster, verifies it, and installs it into the Java / browser
   (NSS) / system trust stores.

After step 6, ArgoCD materialises the development cluster Secret and the App-of-Apps
begins syncing `argocd/local/development/` — installing cert-manager,
external-secrets, Traefik, and external-dns on the development cluster.

> **Note:** ArgoCD pulls charts and Application manifests from Git
> (`github.com/rezakaramad/kubepave` at `HEAD`). Any local chart changes must be
> committed and pushed before ArgoCD can see them.

---

## Endpoints

Once bootstrapped, the HTTPS endpoints resolve via PowerDNS and terminate TLS at Traefik using
the local root CA (trusted after `setup-trust.sh`):

| Service | URL | Cluster |
|---------|-----|---------|
| ArgoCD | [https://argocd.mgmt.rezakara.demo](https://argocd.mgmt.rezakara.demo) | management |
| OpenBao | [https://openbao.mgmt.rezakara.demo](https://openbao.mgmt.rezakara.demo) | management |
| PowerDNS API | [https://powerdns.mgmt.rezakara.demo](https://powerdns.mgmt.rezakara.demo) | management |
| Keycloak | [https://oidc.mgmt.rezakara.demo](https://oidc.mgmt.rezakara.demo) | management |
| Backstage | [https://backstage.mgmt.rezakara.demo](https://backstage.mgmt.rezakara.demo) | management |
| otel-gateway (collectors write here) | [https://gateway-collector.mgmt.rezakara.demo](https://gateway-collector.mgmt.rezakara.demo) | management |
| Platform Grafana | [https://platform.grafana.mgmt.rezakara.demo](https://platform.grafana.mgmt.rezakara.demo) | management |
| Tenant Grafana (off by default) | `https://<tenant>.grafana.mgmt.rezakara.demo` | management |
| otel demo shop | [https://shop.dev.rezakara.demo](https://shop.dev.rezakara.demo) | development |
| Tenant apps | `https://<app>.<tenant-short-name>.dev.rezakara.demo` | development |

Not HTTP, so not behind Traefik:

| Service | Address | Notes |
|---------|---------|-------|
| Kafka bootstrap | `kafka.mgmt.rezakara.demo:9094` | `external` listener, SASL_SSL with a ServiceAccount token |
| Kafka brokers | `kafka-<id>.mgmt.rezakara.demo:9094` | one per broker, advertised to clients |
| Management API server | `https://api.mgmt.k8s.rezakara.demo:6443` | serves the management keys in-cluster |
| Development API server | `https://api.dev.k8s.rezakara.demo:6443` | serves the development keys in-cluster |
| Management issuer | `https://rezakaramad.github.io/kubepave/management` | GitHub Pages, `gh-pages` branch |
| Development issuer | `https://rezakaramad.github.io/kubepave/development` | GitHub Pages, `gh-pages` branch |

ArgoCD supports both Azure AD SSO and the local `admin` account. Retrieve the
admin password with:

```bash
kubectl --context kind-management -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

### DNS names

Everything lives under `rezakara.demo`. The scheme keeps each kind of name in its own subtree, so a
Gateway wildcard never overlaps a name that something else creates:

| Pattern | Used for | Served by | Created by |
|---------|----------|-----------|------------|
| `<app>.mgmt.rezakara.demo` | management apps | default Traefik Gateway, wildcard `*.mgmt.rezakara.demo` | external-dns (management), from HTTPRoutes |
| `<tenant>.grafana.mgmt.rezakara.demo` | Grafana instances | `grafana-traefik` Gateway, wildcard `*.grafana.mgmt.rezakara.demo` | external-dns (management) |
| `<app>.dev.rezakara.demo` | development apps | default Traefik Gateway, wildcard `*.dev.rezakara.demo` | external-dns (development, writing to PowerDNS) |
| `<app>.<tenant-short-name>.dev.rezakara.demo` | tenant apps | the tenant's own Gateway | external-dns, from the tenant's `DNSEndpoint` |
| `kafka.mgmt.rezakara.demo`, `kafka-<id>.mgmt.rezakara.demo` | Kafka `external` listener | LoadBalancer Services (not Traefik) | external-dns, from the Service annotations |
| `api.<env>.k8s.rezakara.demo` | Kubernetes API servers and ServiceAccount issuers | the API server itself on `:6443` | CoreDNS `hosts` in both clusters (`setup-clusters.sh`), no PowerDNS record |

- A Gateway wildcard matches a single label, so `api.mgmt.k8s.rezakara.demo` is not under
  `*.mgmt.rezakara.demo`. That is why the API names sit in the separate `k8s` subtree.
- PowerDNS is seeded with the zones `rezakara.demo`, `mgmt.rezakara.demo` and `dev.rezakara.demo`. The host
  resolves `*.rezakara.demo` through it (systemd-resolved drop-in from `setup-dns.sh`), so the
  `api.<env>.k8s` names do **not** resolve from the host. They resolve only inside the clusters, which is
  all the consumers need. Your kubeconfig uses `127.0.0.1` and does not depend on them.
- TLS: Traefik names use the local root CA. The Kafka listener certificate also comes from the root CA.
  The API servers use the shared cluster CA (`kind-configs/.crt`), and every pod already trusts it through
  its ServiceAccount CA.
- The hostnames are defined in the charts (`traefik`, `openbao`, `keycloak`, `backstage`, `lgtm-grafana`,
  `otel-gateway`, `otel-demo`, `powerdns`, `kafka`) and the API names in `libs/common.sh`. If you add one,
  extend this table.

---

## IP address planning

All ranges are in RFC 1918 Class C space (`192.168.x.x`), chosen to avoid
conflicts with typical office (`10.x.x.x`) and home (`192.168.0–1.x`) LANs.

### Docker bridge network — `192.168.211.64/27`

kind creates a single Docker bridge shared by both clusters. The subnet is
**pre-created with a pinned CIDR** by `setup-clusters.sh` so that the LoadBalancer
IP ranges remain stable across every `kind:down && kind:up` cycle.

```
192.168.211.64/27  (30 usable hosts: .65 – .94)
  .65      gateway (Docker bridge)
  .66      management control-plane node
  .67      development control-plane node
  .68–.74  unallocated
  .75–.84  development LoadBalancer pool   (10 IPs)
  .85–.94  management LoadBalancer pool (10 IPs)
```

Pool sizes are controlled by `LB_MGMT_POOL_SIZE` / `LB_WL_POOL_SIZE` in
`libs/common.sh`. The ranges are committed in
`kubernetes/charts/cilium/values-local-{management,development}.yaml` so ArgoCD can reconcile
them without any runtime injection.

### Pod and service CIDRs

Internal-only — never routed outside the cluster. Pods and services in these
ranges can only be reached through Cilium's eBPF datapath or via a LoadBalancer
VIP from the pool above.

| Cluster | Pod CIDR | Service (ClusterIP) CIDR |
|---------|----------|--------------------------|
| management | `192.168.100.0/24` | `192.168.101.0/24` |
| development   | `192.168.102.0/24` | `192.168.103.0/24` |

### Summary — what's reachable from where

| Address type | Range | Reachable from |
|---|---|---|
| Pod IP | `192.168.100–102.x` | inside the same cluster only |
| ClusterIP | `192.168.101/103.x` | inside the same cluster only |
| LoadBalancer VIP | `192.168.211.75–.94` | host + pods in both clusters (Docker bridge) |
| Node IP | `192.168.211.66–.67` | host + pods in both clusters (Docker bridge) |

---



```bash
# DNS resolves from the host
dig +short openbao.mgmt.rezakara.demo

# Management platform pods
kubectl --context kind-management -n platform-system get pods

# ArgoCD Applications
kubectl --context kind-management -n argocd get applications

# Workload platform pods (installed by ArgoCD)
kubectl --context kind-development -n platform-system get pods

# HTTPS endpoints
curl -s -o /dev/null -w '%{http_code}\n' https://argocd.mgmt.rezakara.demo/
curl -s -o /dev/null -w '%{http_code}\n' https://openbao.mgmt.rezakara.demo/v1/sys/health
```

`dns-test.yaml` is a sample HTTPRoute for testing the external-dns → PowerDNS flow:

```bash
kubectl --context kind-management apply -f dns-test.yaml
dig +short test.mgmt.rezakara.demo
```

---

## Teardown

```bash
./setup-dns.sh reset          # remove the systemd-resolved drop-in
./setup-clusters.sh destroy   # delete both kind clusters
```

The system trust store entry installed by `setup-trust.sh` can be removed with:

```bash
sudo rm /usr/local/share/ca-certificates/rezakara-demo.crt
sudo update-ca-certificates --fresh
```

---

## Directory layout

```
systems/local/kind/
├── README.md              # this file
├── ARCHITECTURE.md        # design decisions
├── libs/
│   ├── common.sh          # shared constants + log helpers
│   └── utils.sh           # kind/LB-pool/context helpers
├── kind-configs/
│   ├── .crt/              # shared cluster CA (generated, gitignored)
│   ├── management.yaml    # kind config for the management cluster
│   └── development.yaml      # kind config for the development cluster
├── setup-clusters.sh      # create/destroy clusters, patch CoreDNS
├── setup-cilium.sh         # Cilium CNI + LoadBalancer pools
├── setup-dns.sh           # PowerDNS + systemd-resolved
├── install-charts.sh      # management stack + ArgoCD + gitops-platform
├── setup-openbao.sh       # OpenBao JWT auth (all clusters)
├── setup-secrets.sh       # secrets to OpenBao + development registration
├── setup-trust.sh         # root CA trust distribution
└── dns-test.yaml          # sample HTTPRoute for DNS testing
```
