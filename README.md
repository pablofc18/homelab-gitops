# homelab-gitops
 
A local Kubernetes homelab managed with **GitOps**. The Git repository is the single source of truth: pushing a change to `main` is the only way anything gets deployed to the cluster.
 
Built on my own machine (Omarchy / Arch Linux) as a hands-on project to learn and demonstrate platform engineering practices: Kubernetes, ArgoCD, Helm, observability and security.
 
> **Status:** work in progress. See the [Roadmap](#roadmap) for what is done and what is next.
 
## Architecture
 
```mermaid
flowchart LR
    Dev[Me] -->|pull request| GH[(GitHub repo<br/>homelab-gitops)]
    REN[Renovate] -->|version bump PRs| GH
    CI[GitHub Actions<br/>yamllint, kubeconform,<br/>Trivy, promtool] -->|required checks| GH

    subgraph PC[Local machine - Docker]
        subgraph KIND[kind cluster: 1 control-plane + 2 workers]
            ARGO[ArgoCD<br/>manages itself] --> ROOT[root app<br/>app-of-apps]
            ROOT --> TRAEFIK[Traefik<br/>ingress controller]
            ROOT --> PLATFORM[Platform<br/>cert-manager, sops-secrets-operator,<br/>kube-prometheus-stack + Grafana]
            ROOT --> APPS[Apps<br/>whoami, Vaultwarden, Gitea]
            TRAEFIK -->|HTTPS| PLATFORM
            TRAEFIK -->|HTTPS| APPS
        end
    end

    GH -->|ArgoCD pulls main and syncs| ARGO
    Browser[Browser / curl] -->|"https://*.localhost"| TRAEFIK
```
 
**How it works**
 
1. `make up` creates the kind cluster, fixes the node addresses, installs ArgoCD and applies the `root` Application. From then on ArgoCD manages itself too (`apps/argocd.yaml`), so upgrading it is a commit like any other.
2. `root` watches the `apps/` folder of this repo. Every YAML in it is itself an ArgoCD `Application`.
3. ArgoCD keeps the cluster in sync with Git (`automated`, `prune`, `selfHeal`). Manual changes in the cluster are reverted.
4. Adding a new service = adding a YAML in `apps/`, commit and push.

> **Detailed design:** [docs/architecture.md](docs/architecture.md)

## Stack
 
| Component | Purpose |
|---|---|
| [kind](https://kind.sigs.k8s.io/) | Local multi-node Kubernetes cluster running inside Docker |
| [ArgoCD](https://argo-cd.readthedocs.io/) | GitOps controller that syncs the cluster with this repo |
| [Traefik](https://traefik.io/) | Ingress controller (HTTP/HTTPS entrypoint to the cluster) |
| [Helm](https://helm.sh/) | Packaging of third-party applications (charts) |
| [cert-manager](https://cert-manager.io/) | TLS certificates for every Ingress, signed by a local CA |
| [SOPS](https://github.com/getsops/sops) + [age](https://github.com/FiloSottile/age) | Secrets encrypted in Git, decrypted in the cluster by [sops-secrets-operator](https://github.com/isindir/sops-secrets-operator) |
| [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) | Prometheus, Alertmanager, Grafana, node-exporter, kube-state-metrics |
| [Vaultwarden](https://github.com/dani-garcia/vaultwarden), [Gitea](https://about.gitea.com/) | First real (stateful) applications |
| GitHub Actions | CI: `yamllint`, `kubeconform`, Trivy, `promtool` and a script test on every PR |
| [Renovate](https://docs.renovatebot.com/) | Automated version bump PRs for charts, images, actions and tools |
| Make | Single-command bootstrap and teardown |
 
## Repository structure
 
```
homelab-gitops/
├── bootstrap/
│   ├── kind-config.yaml     # Cluster definition (nodes, port mappings, labels)
│   └── root-app.yaml        # ArgoCD root Application (app-of-apps)
├── apps/                    # One ArgoCD Application per service (watched by root)
│   ├── argocd.yaml          # ArgoCD itself (self-managed)
│   ├── cert-manager.yaml
│   ├── cert-manager-issuers.yaml
│   ├── gitea.yaml
│   ├── gitea-secrets.yaml
│   ├── kube-prometheus-stack.yaml
│   ├── monitoring.yaml
│   ├── sops-secrets-operator.yaml
│   ├── traefik.yaml
│   ├── vaultwarden.yaml
│   └── whoami.yaml
├── manifests/               # Custom manifests / values referenced by apps
│   ├── argocd/              # Kustomization over the pinned upstream ArgoCD install.yaml
│   ├── cert-manager-issuers/
│   ├── gitea-secrets/
│   ├── monitoring/          # Grafana admin secret, dashboards, SLO rules
│   ├── vaultwarden/
│   └── whoami/
├── tests/prometheus/        # Unit tests for the Prometheus rules (promtool)
├── scripts/                 # Node address pinning; CI helpers: tool install, manifest validation, rule and script tests
├── .github/workflows/       # CI (lint.yaml)
├── docs/                    # Extra documentation
├── Makefile
├── renovate.json            # Automated dependency update PRs
├── .sops.yaml               # Which files SOPS encrypts, and with which age public key
├── .trivyignore.yaml        # Accepted Trivy findings, each with a justification
├── .yamllint                # yamllint rules
└── README.md
```
 
`bootstrap/` holds what is applied **manually once** to start the cluster. `apps/` and `manifests/` are managed by GitOps.
 
## Prerequisites
 
- Linux with Docker running
- [kind](https://kind.sigs.k8s.io/), [kubectl](https://kubernetes.io/docs/tasks/tools/), [Helm](https://helm.sh/), [argocd CLI](https://argo-cd.readthedocs.io/en/stable/cli_installation/), make
On Arch Linux:
 
```bash
sudo pacman -S kubectl helm k9s kind argocd sops age
```

- An age key for SOPS (see [Secrets](#secrets-sops--age)). On a fork, generate your own and put its public key in `.sops.yaml`:

```bash
mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt && chmod 600 ~/.config/sops/age/keys.txt
```
 
## Quick start
 
```bash
git clone https://github.com/pablofc18/homelab-gitops.git
cd homelab-gitops
 
# 1. Point the root app to your fork
#    Edit bootstrap/root-app.yaml and set spec.source.repoURL
 
# 2. Create the cluster, install ArgoCD and start syncing
make up
 
# 3. Check everything
make status
```
 
Verify the ingress is listening. Plain HTTP is always redirected to HTTPS (`301` for `GET`, `308` for other methods), and a `404` from Traefik is the expected response for unknown hosts (`-k` because an unknown host gets Traefik's self-signed default certificate):
 
```bash
curl -i http://localhost
curl -ik https://localhost
```
 
Verify TLS end to end with the `whoami` test app. Its certificate is signed by the lab's own CA, so pass that CA to `curl`:
 
```bash
kubectl get secret homelab-ca -n cert-manager -o jsonpath='{.data.ca\.crt}' | base64 -d > homelab-ca.crt
curl --cacert homelab-ca.crt https://whoami.localhost
```

### Secrets (SOPS + age)

Secrets live in Git encrypted with [SOPS](https://github.com/getsops/sops) and an [age](https://github.com/FiloSottile/age) key, as `SopsSecret` resources in files named `*.sops.yaml` under `manifests/`. [sops-secrets-operator](https://github.com/isindir/sops-secrets-operator) decrypts them inside the cluster and creates the real `Secret`, so ArgoCD never sees plain-text values.

- The age **private** key stays on the host (`~/.config/sops/age/keys.txt`) and is never committed. `make up` loads it into the cluster as the Secret `sops-age-key` (the only secret not managed from Git); `make sops-key` does the same on an existing cluster.
- **Back up the private key** (e.g. in a password manager). Without it, nothing encrypted in this repo can be decrypted again.
- Encrypt in place before committing: `sops -e -i manifests/<app>/<name>.sops.yaml`. Edit later with `sops manifests/<app>/<name>.sops.yaml`. CI fails if any `*.sops.yaml` is not encrypted.
- Example: `manifests/whoami/whoami-test-secret.sops.yaml` becomes the Secret `whoami-test` in the `whoami` namespace.
 
### Access the ArgoCD UI
 
```bash
make argocd-password   # initial admin password
make argocd-ui         # port-forward, keep it running
```
 
Open <https://localhost:8080> (self-signed certificate warning is expected) and log in as `admin`.

### Grafana

Dashboards and alerts at <https://grafana.localhost> (trust the lab CA, see above). The admin credentials come from `manifests/monitoring/grafana-admin.sops.yaml`; read the password locally:

```bash
sops -d --extract '["spec"]["secretTemplates"][0]["stringData"]["admin-password"]' manifests/monitoring/grafana-admin.sops.yaml
```

The *Services (Traefik)* dashboard shows request rate, errors and latency per app, and the SLO burn-rate alerts are under *Alerting* → *Alert rules*. Dashboards are provisioned from Git, so edit their JSON in `manifests/monitoring/` instead of saving them in the UI.

### Vaultwarden

Bitwarden-compatible password manager at <https://vaultwarden.localhost>, with its data (SQLite) on a PersistentVolumeClaim. Test data only for now: see [Known limitations](#known-limitations).

- Public signups are closed. Invite a user from the admin panel (`/admin` → *Users* → *Invite User*); with no SMTP configured nothing is emailed, but the invited address can then register at `/#/register`.
- The admin panel password lives only in your own password manager. Git and the cluster only hold its Argon2id hash, in `manifests/vaultwarden/vaultwarden-admin.sops.yaml`.
- Manage settings through the env vars in `manifests/vaultwarden/statefulset.yaml`, not by saving them in `/admin`: that writes `/data/config.json`, which overrides the env vars and is invisible to Git.

Rotate the admin password (run in your own terminal; nothing is printed or written in plain text):

```bash
pw="$(openssl rand -base64 32)"
printf '%s' "$pw" | wl-copy
read -rp "Password copied. Save it in your password manager, then press Enter... "
hash="$(printf '%s' "$pw" | argon2 "$(openssl rand -base64 32)" -e -id -k 65540 -t 3 -p 4)"
sops set manifests/vaultwarden/vaultwarden-admin.sops.yaml \
  '["spec"]["secretTemplates"][0]["stringData"]["admin-token"]' "\"$hash\""
unset pw hash; wl-copy --clear
```

After the change is merged and synced, restart the pod: env vars are read only at container start, so an updated Secret is not picked up on its own.

```bash
kubectl rollout restart statefulset/vaultwarden -n vaultwarden
```

### Gitea

Self-hosted Git service at <https://gitea.localhost>, backed by SQLite on a PersistentVolumeClaim. Like Vaultwarden, it only holds test data (see [Known limitations](#known-limitations)).

- Log in as `gitea_admin`. Read the password locally (it is generated randomly and only stored encrypted in Git):

  ```bash
  sops -d --extract '["spec"]["secretTemplates"][0]["stringData"]["password"]' manifests/gitea-secrets/gitea-admin.sops.yaml
  ```

- To change it, edit the file with `sops manifests/gitea-secrets/gitea-admin.sops.yaml` and merge. The chart resets the admin password from the Secret on every pod start (`passwordMode: keepUpdated`), but an updated Secret does not restart the pod, so run `kubectl rollout restart deployment/gitea -n gitea` once it is synced. Do not change the `username`: the admin is looked up by name, so a new one would be created and the old admin left active with its last password.
- Public sign-up is disabled: create users from *Site Administration* → *User Accounts*.
- Clone over HTTPS only (SSH is disabled, it would need another host port). Git needs the lab CA:

  ```bash
  git -c http.sslCAInfo=homelab-ca.crt clone https://gitea.localhost/<user>/<repo>.git
  ```
 
### After a host reboot

Docker starts the node containers when it starts itself. If only its socket is enabled (`systemctl is-enabled docker.service` says `disabled`), that is not at boot but at the first `docker` command, and every site is down until then. `sudo systemctl enable docker.service` makes it start at boot.

Check the pod network, because ArgoCD can show every app as `Synced` and `Healthy` while no pod can reach another. This also starts Docker if nothing has yet:

```bash
make check-network
```

It waits up to three minutes for a cluster that is still starting. If that is not enough it says so, and there is nothing to repair yet: run it again later. If a node is stopped, it prints the command that starts it. Only when a node or pod has a wrong address does it recommend the repair:

```bash
make pin-node-ips
```

A cluster created before `make up` fixed the node addresses needs `make pin-node-ips` once. It restarts the nodes, so every app is down for a minute or two; data on volumes is kept. The cause is explained in [docs/architecture.md](docs/architecture.md#node-addresses-and-host-reboots).

### Tear down
 
```bash
make destroy
```
 
The cluster is disposable by design: everything can be rebuilt from this repo with `make up`.
 
## Make targets
 
| Target | Description |
|---|---|
| `make up` | Create the cluster, fix its node addresses, install ArgoCD and apply the root app |
| `make destroy` | Delete the cluster |
| `make status` | Show nodes, ArgoCD applications and all pods |
| `make check-network` | Wait for the cluster to start, then check that every pod has an address from its own node's range (read-only) |
| `make pin-node-ips` | Restart the nodes with fixed Docker addresses; also repairs the wrong addresses `make check-network` finds |
| `make argocd-ui` | Port-forward the ArgoCD UI to `localhost:8080` |
| `make argocd-password` | Print the initial ArgoCD admin password |
| `make sops-key` | Load the local age private key into the cluster (also run by `make up`) |
| `make lint` | Run `yamllint` on the repo |
| `make validate` | Render all apps and validate them with `kubeconform` |
| `make scan` | Render all apps and scan them with Trivy (fails on HIGH/CRITICAL) |
| `make test-rules` | Check the Prometheus rules and run their unit tests with `promtool` |
| `make test-node-network` | Test what `make check-network` concludes about a starting, broken or stopped cluster (needs no cluster) |
 
## Design decisions
 
- **kind instead of a VM-based cluster (for now):** starts in about a minute and is easy to destroy and recreate, ideal for iterating on GitOps. A k3s-on-VMs iteration is planned (see roadmap).
- **App-of-apps pattern:** a single `root` Application bootstraps every other one, so the bootstrap is a single `kubectl apply`.
- **Traefik instead of ingress-nginx:** the Kubernetes project retired ingress-nginx in March 2026 and no longer maintains it, so I chose an actively maintained controller. Gateway API is a candidate for a later iteration.
- **`hostPort` + `nodeSelector` for ingress:** kind has no cloud load balancer. Traefik binds ports 80/443 on the control-plane node, which kind maps to the host. In a cloud cluster this would be a `LoadBalancer` Service.
- **`prune` and `selfHeal` enabled:** Git is authoritative. Resources removed from Git are removed from the cluster, and manual drift is reverted.

## Known limitations
 
- kind clusters are meant for development, not for staying up across reboots. `make up` fixes the node addresses so that pods keep a working network after one. If the sites do not answer after a reboot, see [After a host reboot](#after-a-host-reboot).
- Vaultwarden and Gitea data live on kind's local-path storage: a directory inside one node container, deleted with the PVC or by `make destroy`, and with no backups yet. Do not store real passwords or repositories in them until backups are in place.
- SLO alerts have no Alertmanager receiver, so they only show up in Grafana (*Alerting* → *Alert rules*) and nobody gets notified. Prometheus has no persistent volume either, so recreating its pod empties the SLO windows.

## Roadmap
 
- [x] kind cluster with 3 nodes
- [x] ArgoCD with app-of-apps bootstrap, managing itself from Git
- [x] Traefik ingress controller
- [x] Pin all chart versions
- [x] CI: `yamllint`, `kubeconform`, Trivy and `promtool` rule tests on pull requests
- [x] Renovate for automated dependency updates
- [x] cert-manager (TLS) with a local CA
- [x] kube-prometheus-stack: Prometheus, Alertmanager, node-exporter, kube-state-metrics
- [x] Secrets management with SOPS + age (sops-secrets-operator)
- [x] Grafana at `https://grafana.localhost`, admin credentials from SOPS
- [x] HTTP always redirected to HTTPS at the Traefik entrypoint
- [x] Vaultwarden at `https://vaultwarden.localhost`: StatefulSet + PVC, admin token from SOPS
- [x] Gitea at `https://gitea.localhost`: Helm chart with SQLite, admin credentials from SOPS
- [x] Observability: Traefik metrics, Grafana dashboard, availability and latency SLOs with burn-rate alerts
- [ ] Backups for stateful apps (postponed)
- [ ] Phase 2: multi-VM k3s cluster with Terraform (libvirt) + Ansible, reusing this GitOps repo

## What I'm learning

This project is my sandbox for learning Kubernetes and exploring platform engineering practices, including declarative infrastructure, reconciliation loops, ingress, Helm, and observability.
