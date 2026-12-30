<p align="center" width="100%">
    <img width="32%" src="./logo.svg">
</p>
<h1 align="center" >
  A paved road to Kubernetes for developers
</h1>
<p align="center" >
  This repository serves as a central hub for building an internal developer platform.
</p>
<p align="center" >
  <img src="https://img.shields.io/badge/Internal_Developer_Platform-a?logo=devbox&labelColor=555555&color=2F855A&logoColor=white" />
  <img src="https://img.shields.io/badge/ArgoCD-a?logo=argo&labelColor=555555&color=orange&logoColor=white" />
  <img src="https://img.shields.io/badge/Kubernetes-k?logo=kubernetes&labelColor=555555&color=326CE5&logoColor=white" />
  <img src="https://img.shields.io/badge/Helm-a?logo=helm&labelColor=555555&color=0F1689&logoColor=white" />

</p>

## � Table of Contents

- [The layout](#the-layout)
- [Getting started](#getting-started)
  - [Bootstrap Azure EntraID](#bootstrap-azure-entraid-opentofu)
    - [Prerequisites](#prerequisites)
    - [State management (no cloud backend)](#state-management-no-cloud-backend)
  - [Bootstrap](#bootstrap)
- [Destroy everything](#destroy-everything)
  - [Argo CD SSO](#argo-cd-sso)
- [Why Task](#why-task)
- [Where it runs](#where-it-runs)

## The layout 

This repository is organized around three main layers of the platform:
- **Argo CD:** Defines and manages the GitOps configurations deployed across the platform's Kubernetes clusters.

- **Infrastructure:** Contains the configurations used to bootstrap, provision, and manage the underlying infrastructure, currently limited to [local/](./local/) and [azure](./azure/). These configurations are relatively static and are rarely modified after initial provisioning

- **Kubernetes:** Contains reusable Helm charts and Kubernetes resources used across the platform.

## Getting started

### Bootstrap Azure EntraID

[azure](./azure/) bootstraps identity resources in **Microsoft Entra ID** using OpenTofu.

It provisions:
- App registrations (Argo CD, Crossplane, Keycloak, Backstage, etc.)
- Service Principals (Enterprise Applications)
- App Roles and RBAC assignments
- Required API permissions

#### Prerequisites

After you install [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli?view=azure-cli-latest), login to Azure:
```bash
az login
```

You may want to verify the active tenant:
```bash
az account show
```

[Install OpenTofu](https://opentofu.org/docs/intro/install/) and verify:
```bash
tofu version
```
Install **[GnuPG](https://www.gnupg.org/download/)**; (normally included by default on Ubuntu). Since I don't have any cloud object storage, I'm using GnuPG to encrypt OpenTofu state files before pushing them to the Git repository:

```bash
gpg --version
```

**Initialize & apply**:
```bash
task azure:up
```
**Destoy**:
```bash
task azure:down
```

#### State management (no cloud backend):

- State is stored in Git and encrypted before pushing to remote.
- Yes, this is a bit manual; that’s the price of avoiding a paid backend 🙂.

- When you run `task azure:up`, encryption and decryption of the Terraform state file are handled automatically.

If you need to manage it manually:

**Encrypt the state file:**
```bash
gpg --encrypt --recipient "$(pass private/tofu/gpg-recipient)" terraform.tfstate
```

Decrypt the state file:
```bash
gpg -d terraform.tfstate.gpg > terraform.tfstate
```

I stored the GPG key in my local password manager, [pass](https://www.passwordstore.org/).

Commit encrypted file:
```
git add terraform.tfstate.gpg
git commit -m "Add encrypted state"
```
### Bootstrap

Make sure [Task](https://taskfile.dev/docs/installation) is installed on your local machine.

```
task --version
```

Clone the repository:
```bash
git clone git@github.com:rezakaramad/kubepave.git && cd kubepave
```
Check dependencies:

```bash
task check
```

Bootstrap everything at once:

```bash
task kind:up
```

Load the Argo CD admin password and OpenBao token into your shell:

```bash
source .platform.env
```

Copy secrets to your clipboard:

```bash
printf %s "$OPENBAO_ROOT_TOKEN" | xclip -selection clipboard
```
```bash
printf %s "$ARGOCD_ADMIN_PASSWORD" | xclip -selection clipboard
```

## Destroy everything

```bash
task kind:down
```
---

#### Argo CD SSO
After the platform boots up, you must restart the Argo CD server to enable SSO.
During bootstrap, OIDC is configured and the `argocd-secret` is updated with the OIDC client secret. However, the `argocd-server` does not automatically reload this secret, which causes SSO login to fail (e.g. `invalid_client errors`).

To ensure Argo CD picks up the updated client secret, restart the server:
```
kubectl rollout restart deployment argocd-server -n argocd
```
> ⚠️ This is a one-time requirement after bootstrap or whenever the OIDC client secret changes.

#### OpenBao OIDC mount accessor
Every `task kind:up` recreates the OpenBao instance from scratch, and enabling
the `oidc` auth method assigns a **new, random mount accessor** (`auth_oidc_<id>`).
The per-tenant OpenBao `GroupAlias` is pinned to this accessor, so a value left
over from a previous run is stale and the alias fails to reconcile with:
```
Code: 400. Errors: * invalid mount accessor "auth_oidc_xxxxxxxx"
```

After each bootstrap, copy the freshly captured accessor into the crossplane
values and re-apply:
```bash
# The bootstrap saved the current accessor to .platform.env
grep OPENBAO_OIDC_ACCESSOR .platform.env
```
Paste that value into `openbaoProvider.oidcAccessor` in
[`kubernetes/charts/crossplane/values-local-management.yaml`](kubernetes/charts/crossplane/values-local-management.yaml),
then sync the crossplane release so the tenant `GroupAlias` picks it up.

The tenant JWT backend (`jwt-development-tenants`) has its own accessor that
goes stale the same way. Copy `OPENBAO_TENANT_ACCESSOR` from `.platform.env`
into `openbaoProvider.tenantAccessor` in the same file, otherwise tenants cannot
read their secrets.

> ⚠️ Required after every `task kind:up` (or any time OpenBao is recreated),
> because the mount accessor is regenerated each time.

## Why Task

Task lets you define:
- which scripts run
- in what order
- with which variables
All in a clean and readable way — nothing fancy.

Compared to a **Makefile**, Task feels simpler and more human-friendly.  
Make is extremely powerful, but its syntax and behavior were originally designed for build systems rather than general project automation.

Tools like **Just** take a similar approach to improving the developer experience.  
A **Justfile** is great for running small command recipes and replacing simple Makefiles, but it focuses more on being a command runner than a task orchestrator.

**Task**, on the other hand, provides features that fit this project better:
- explicit task dependencies
- built-in parallel execution
- environment and variable handling
- cross-platform behavior

So while **Make**, **Just**, and **Task** all solve similar problems, Task strikes a nice balance between simplicity and automation for this repository.

But there’s no perfect tool for everyone — and this is no exception.

## Where it runs

It started with [Minikube](https://minikube.sigs.k8s.io/docs/) for local development. It now uses [Kind](https://kind.sigs.k8s.io/) to keep the setup lightweight and to make the networking less complex.

It may later be extended to support additional environments, including AWS and GCP, but for now, I'm trying to avoid spending money on cloud hyperscalers. 

For local setup, plain **shell scripts** work best, they run everywhere without extra dependencies.
You don't have to use the scripts, but they make bootstrapping easier.

So the repo uses a few scripts to start clusters, install components and wire everything together to get you up and running quickly.

The scripts are only used for local setup. Cloud environments will be fired up with something like OpenTofu.

---
<p align="left">Made with 🤓, 🐧 and 🍷.</p>
