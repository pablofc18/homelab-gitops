# Architecture

This document explains how the homelab is built, how its pieces interact and why the main design decisions were made. For setup instructions see the [README](../README.md).

## 1. Goals

- **Declarative:** the desired state of the cluster lives in Git.
- **Reproducible:** the whole environment can be rebuilt from scratch with one command.
- **Disposable:** destroying the cluster is cheap and safe, because nothing important lives only inside it.
- **Realistic:** use the same tools and patterns found in production platform engineering.

## 2. Layers

```mermaid
flowchart TB
    subgraph L4[Applications layer]
        APPS[whoami - smoke test<br/>Vaultwarden, Gitea - stateful apps]
    end
    subgraph L3[Platform layer]
        ARGO[ArgoCD - GitOps controller]
        TRAEFIK[Traefik - ingress]
        CERT[cert-manager - TLS, local CA]
        SOPS[sops-secrets-operator - secrets]
        MON[kube-prometheus-stack - metrics, alerts, Grafana]
    end
    subgraph L2[Kubernetes layer]
        K8S[kind cluster: 1 control-plane + 2 workers]
    end
    subgraph L1[Host layer]
        DOCKER[Docker on Omarchy / Arch Linux]
    end

    L4 --> L3 --> L2 --> L1
```

| Layer | Components | Managed by |
|---|---|---|
| Host | Docker, Linux | Manual (my workstation) |
| Kubernetes | kind cluster (3 nodes as containers) | `make up` / `bootstrap/kind-config.yaml` |
| Platform | ArgoCD, Traefik, cert-manager, sops-secrets-operator, kube-prometheus-stack | ArgoCD, including ArgoCD itself after the bootstrap install |
| Applications | whoami (smoke test), Vaultwarden, Gitea | ArgoCD, from `apps/` |

## 3. Cluster topology

```
Host (Docker)
├── homelab-control-plane   label: ingress-ready=true
│                           host ports 80 and 443 mapped to the node
├── homelab-worker
└── homelab-worker2
```

- Every Kubernetes node is a Docker container created by kind.
- Only the control-plane node publishes ports 80 and 443 to the host (`extraPortMappings`). That is why Traefik is scheduled there.
- The control-plane node carries the label `ingress-ready=true`, which Traefik's `nodeSelector` matches.

### Node addresses and host reboots

Every node owns a pod range (`spec.podCIDR`, a `/24`), and kindnet, kind's CNI plugin, writes it to `/etc/cni/net.d/10-kindnet.conflist` on the node. containerd takes the address of each new pod from the range in that file.

kind-specific: Docker hands out container addresses again on every host reboot, so the nodes can swap them, and kindnet recognises its own `Node` object **by address**. The two together can break the pod network:

```mermaid
sequenceDiagram
    participant D as Docker
    participant K as kubelet (worker)
    participant N as kindnet (worker)
    participant F as CNI config file
    participant P as Pods (worker)

    Note over D,P: Reboot 1: the addresses move
    D->>K: worker gets a new address
    K->>N: started with the old address, still in the Node object
    N->>N: the old address now belongs to worker2: "I am worker2"
    N->>F: writes worker2's pod range
    Note over D,P: Reboot 2: even if nothing moves
    F->>P: pods start before kindnet corrects the file
    P->>P: addresses from worker2's range, some duplicated
```

Cluster DNS and every site can fail this way while ArgoCD still shows everything as `Synced` and `Healthy`: the objects match Git, and the kubelet probes each pod from inside its own node.

`make up` avoids it with `make pin-node-ips` (`scripts/node-network.sh`), which reconnects each node to the Docker network with a fixed address. With an address that never changes, the one kindnet starts with is always right. The addresses are the last ones of the network, because Docker hands out the lowest free one: a node whose address was taken by another container would not start. The script also deletes the old CNI config before restarting the nodes, so the same command repairs a cluster that is already broken.

`make check-network` finds the problem. A cluster that is still starting is not a broken one, and the repair takes every site down, so the check only trusts what belongs to the current start:

- The API server refuses connections, or answers `Forbidden`, until it has loaded its data. That says nothing about addresses, so the check waits.
- The CNI config file on a node is the one from before the restart until kindnet writes it again, about 20 seconds after the node starts. The check compares the two times and waits for the new file.
- The API can still show a pod's address from before the restart. The check asks containerd on each node instead.

## 4. Bootstrap flow

What `make up` does, in order:

```mermaid
sequenceDiagram
    participant Me as make up
    participant Kind as kind
    participant K8s as Kubernetes API
    participant Argo as ArgoCD
    participant Git as GitHub repo

    Me->>Kind: create cluster (bootstrap/kind-config.yaml)
    Kind-->>K8s: 3 nodes ready
    Me->>Kind: make pin-node-ips: restart the nodes with fixed addresses
    Me->>K8s: create namespace argocd
    Me->>K8s: apply ArgoCD (kustomize build manifests/argocd)
    Me->>K8s: wait for argocd-server available
    Me->>K8s: make sops-key: Secret sops-age-key (age private key from the host)
    Me->>K8s: apply bootstrap/root-app.yaml
    K8s-->>Argo: root Application created
    Argo->>Git: clone repo, read apps/
    Argo->>K8s: create one Application per YAML in apps/
    Argo->>K8s: sync each app (Helm charts, kustomize, plain manifests)
```

Only three things are applied by hand: the ArgoCD install, the age key Secret and `root-app.yaml`. Everything else comes from Git, and even the ArgoCD install is only applied by hand once: `make up` builds it from the same `manifests/argocd/` that `apps/argocd.yaml` then keeps in sync, so ArgoCD manages itself from the first sync on. The age key is the one secret that cannot come from Git, because it is what decrypts the secrets in Git (see [Security considerations](#14-security-considerations)).

## 5. App-of-apps pattern

```mermaid
flowchart TD
    GIT[(Git: apps/ folder)] --> ROOT[Application: root]

    subgraph HELM[Source: upstream Helm chart]
        TRAEFIK[traefik]
        CM[cert-manager]
        SOPS[sops-secrets-operator]
        KPS[kube-prometheus-stack]
        GITEA[gitea]
    end

    subgraph REPO[Source: path in this repo, manifests/]
        ARGOCD[argocd<br/>kustomize]
        ISSUERS[cert-manager-issuers]
        MON[monitoring]
        GSEC[gitea-secrets]
        VW[vaultwarden]
        WHOAMI[whoami]
    end

    ROOT --> HELM
    ROOT --> REPO
    ISSUERS -.->|companion| CM
    MON -.->|companion| KPS
    GSEC -.->|companion| GITEA
```

A chart only takes values, so the extra resources an app needs (issuers, dashboards, rules, `SopsSecret`s) live in a companion app that points to `manifests/<name>/`.

- `root` points to the `apps/` folder of this repo.
- Each file in `apps/` is itself an ArgoCD `Application`.
- Each of those apps points to its own source: a Helm chart repository, or a path inside this repo (`manifests/`).
- Adding a service means adding one file to `apps/`. Removing one means deleting the file (`prune` cleans the cluster).
- `root` syncs all apps at the same time, there is no ordering between them. An app that uses another app's CRDs (e.g. `cert-manager-issuers` needs cert-manager's `ClusterIssuer` CRD and webhook) adds `SkipDryRunOnMissingResource=true` and a `retry` policy, so on a fresh cluster it keeps retrying until its dependency is ready.

## 6. Reconciliation loop

ArgoCD runs a continuous control loop:

```mermaid
flowchart LR
    A[Desired state<br/>Git] --> C{Compare}
    B[Actual state<br/>Cluster] --> C
    C -->|Equal| D[Synced]
    C -->|Different| E[OutOfSync]
    E -->|automated sync| F[Apply changes]
    F --> B
```

| Setting | Effect |
|---|---|
| `automated` | Syncs without manual approval |
| `prune: true` | Deletes cluster resources that were removed from Git |
| `selfHeal: true` | Reverts manual changes made directly in the cluster |
| `CreateNamespace=true` | Creates the destination namespace if it does not exist |

Git is polled periodically (about every 3 minutes by default). A manual refresh in the UI forces an immediate check.

## 7. Network path

How a request reaches a service:

```mermaid
flowchart LR
    B[Browser / curl] -->|localhost:443| H[Host port 443]
    H -->|Docker port mapping| N[control-plane node :443]
    N -->|hostPort| T[Traefik pod]
    T -->|Ingress rule match| S[Service]
    S --> P[Application pod]
    T -.->|no matching rule| X[404]
    B -.->|localhost:80| R[301/308 redirect to https]
```

- Port 80 only redirects: the `web` entrypoint answers every request with a permanent redirect to the same URL over HTTPS, so no service is ever served in plain text. Traefik sends `301` for `GET` (the classic code every client understands) and `308` for any other method, because `308` keeps the method and body, so a redirected `POST` stays a `POST`.
- For hosts without an Ingress rule, Traefik answers `404` over HTTPS, with its built-in self-signed default certificate (no Ingress means no cert-manager certificate). That confirms the path from host to Traefik works.
- TLS terminates at Traefik. An Ingress with the `cert-manager.io/cluster-issuer: homelab-ca` annotation and a `spec.tls` section makes cert-manager create a `Certificate` (owned by the Ingress) and store it in the Secret named in `spec.tls`, which Traefik serves on port 443. `whoami.localhost` is the reference example.
- Hostnames use `*.localhost`, which resolves to `127.0.0.1` without DNS (RFC 6761). kind-specific: a real setup would use a real domain and an ACME issuer.
- Inside the cluster, Traefik's own Service is `ClusterIP`: external traffic does not enter through it, but through the `hostPort`.
- In a cloud environment this would be replaced by a `LoadBalancer` Service in front of Traefik.

## 8. Traefik configuration for kind

| Value | Why |
|---|---|
| `service.spec.type: ClusterIP` | kind has no cloud load balancer, so `LoadBalancer` would stay pending |
| `ports.web.hostPort: 80`, `ports.websecure.hostPort: 443` | Bind the node ports mapped to the host |
| `nodeSelector: ingress-ready=true` | Run only on the node that exposes the ports |
| `tolerations` for `node-role.kubernetes.io/control-plane` | Control-plane nodes are tainted by default; this lets Traefik run there |
| `updateStrategy.rollingUpdate: maxUnavailable: 1, maxSurge: 0` | With `hostPort` on a single node, the default surge rollout deadlocks: the new pod stays `Pending` because the old one holds ports 80/443. Replacing the pod costs a few seconds of downtime per upgrade |
| `providers.kubernetesIngress.ingressEndpoint.ip: 127.0.0.1` (and `publishedService.enabled: false`) | Traefik writes this address into every Ingress status. Copying it from the `ClusterIP` Service would leave it empty, and ArgoCD reports Ingresses without an address as `Progressing` forever |

## 9. Persistent storage

Vaultwarden is the first stateful app: its SQLite database, attachments and RSA keys live in `/data`, backed by a PersistentVolumeClaim.

```mermaid
flowchart LR
    STS[StatefulSet vaultwarden] --> POD[Pod vaultwarden-0]
    POD -->|mounts /data| PVC[PVC vaultwarden-data<br/>declared in Git]
    PVC -->|bound by local-path-provisioner| PV[PV pvc-...]
    PV -->|hostPath + nodeAffinity| DIR[Directory on homelab-worker2]
```

- **Dynamic provisioning:** the repo only declares the claim (1Gi, `ReadWriteOnce`, StorageClass `standard`). kind's local-path-provisioner creates the PV. Its `volumeBindingMode: WaitForFirstConsumer` keeps the claim `Pending` until a pod uses it, so the directory is created on the node the scheduler picks.
- **The volume is pinned to that node:** the PV has a `nodeAffinity` for it, so the pod always runs there. If the node is lost, so is the data. kind-specific: a real cluster would use a network CSI driver (Longhorn, Ceph, a cloud disk) that can attach the volume elsewhere.
- **Pod and volume have separate lifecycles:** deleting the pod keeps the data; deleting the PVC (or removing `pvc.yaml` from Git, which `prune` turns into a deletion) or the cluster destroys it, because the reclaim policy is `Delete`.
- **At most one pod:** `ReadWriteOnce` limits mounts to one **node**, not one pod, so it does not stop two pods on the same node from opening the database. A Deployment's ReplicaSet starts a replacement as soon as a pod is deleted, while the old one is still terminating. A StatefulSet only recreates `vaultwarden-0` once the old pod is gone. The cost is availability: if the node dies, the pod is not replaced until Kubernetes confirms the old one no longer exists. `ReadWriteOncePod` would enforce this at the volume level, but needs a CSI driver.
- **Not in Git:** the data itself, and `/data/config.json` if settings are saved in the admin panel (it overrides the env vars declared in Git, and `selfHeal` cannot see it).

Gitea follows the same model (SQLite, repositories and queues on one local-path volume), with two differences: the Helm chart creates the PVC (protected from pruning with `Delete=false`) and runs a Deployment with `strategy: Recreate` instead of a StatefulSet. See the trade-offs in [section 12](#12-design-decisions-and-trade-offs).

## 10. Observability

```mermaid
flowchart LR
    T[Traefik<br/>metrics per service] -->|ServiceMonitor| P[Prometheus]
    K[node-exporter,<br/>kube-state-metrics, kubelet] --> P
    R[PrometheusRules<br/>SLO burn-rate alerts] -->|ruleSelector| P
    P -->|firing alerts| AM[Alertmanager<br/>no receiver yet]
    P --> G[Grafana]
    D[Dashboards<br/>ConfigMaps in monitoring] -->|sidecar| G
```

- Traefik sees every request at the edge, so request rate, status codes and latency are measured for every app without instrumenting them.
- Prometheus only picks up `ServiceMonitor`s and `PrometheusRule`s labelled `release: kube-prometheus-stack`. Rules and dashboards live in `manifests/monitoring/`; the rules are unit tested in CI with `promtool` (`tests/prometheus/`).
- The SLOs are availability (99% non-5xx) and latency (99% of HTTP requests within 300 ms), both over 30 days with multi-window, multi-burn-rate alerts.

## 11. Repository layout and ownership

| Path | Purpose | Applied by |
|---|---|---|
| `bootstrap/kind-config.yaml` | Cluster definition for the `kind` tool | `make up` (manual, once) |
| `bootstrap/root-app.yaml` | Entry point of GitOps | `make up` (manual, once) |
| `apps/` | ArgoCD Applications, one per service | ArgoCD (via `root`) |
| `manifests/argocd/` | ArgoCD's own installation (kustomization) | `make up` once, then ArgoCD (`apps/argocd.yaml`) |
| `manifests/` | Raw manifests and values used by apps | ArgoCD |
| `tests/prometheus/` | `promtool` unit tests for the `PrometheusRule`s | CI only, never deployed |
| `scripts/`, `.github/workflows/` | CI: tool install, render + validate + scan, rule and script tests | GitHub Actions and `make lint/validate/scan/test-rules/test-node-network` |
| `renovate.json` | Version bump PRs | Renovate |
| `docs/` | Documentation | n/a |

`kind-config.yaml` is deliberately kept out of `apps/`: it is not a Kubernetes resource and exists before the cluster does.

## 12. Design decisions and trade-offs

| Decision | Alternative | Reasoning |
|---|---|---|
| kind | k3s on VMs, minikube | Fastest to create and destroy; ideal for iterating. Less persistent across reboots. VM-based k3s is planned as phase 2. |
| Node addresses fixed by a script (`make pin-node-ips`) | Deleting the misplaced pods after each reboot; replacing kindnet with another CNI plugin | kind has no option for fixed node addresses. Deleting pods treats the symptom and has to be repeated. Another CNI plugin would be one more component to run and a cluster rebuild. Phase 2 (k3s on VMs) makes it unnecessary. |
| ArgoCD | Flux | Widely used, strong UI that helps while learning. |
| App-of-apps | ApplicationSet | Simpler to understand first; ApplicationSet can be adopted later. |
| Traefik | ingress-nginx | ingress-nginx was retired by the Kubernetes project in March 2026 and is no longer maintained. |
| Public repo | Private repo with credentials | No credential setup needed for ArgoCD, and the repo doubles as a portfolio. Secrets must never be committed in plain text. |
| Helm for third-party apps | Raw manifests | Charts handle complexity; values stay in Git. |
| Local CA (`homelab-ca` ClusterIssuer) | ACME / Let's Encrypt | kind-specific: no public domain, so ACME cannot validate ownership. cert-manager runs its own CA, bootstrapped by a self-signed issuer. The CA has an X.509 name constraint (`*.localhost` only), so trusting it on the host cannot be abused to impersonate other domains. With a real domain this becomes an ACME issuer with DNS-01; Certificates and Ingresses stay the same. |
| No scraping of kube-controller-manager, kube-scheduler, etcd and kube-proxy | Patch kind's kubeadm config to bind their metrics on `0.0.0.0` | kind-specific: they only listen on the node's `127.0.0.1`, so their targets are always down and their alerts always fire. Exposing them needs a `kind-config.yaml` change and a cluster rebuild; revisit in phase 2 (k3s). |
| Grafana with a namespaced Role, sidecars watching only `monitoring` | Chart default: sidecars search all namespaces | The default ClusterRole grants list/watch on every Secret in the cluster (the chart cannot split ConfigMaps from Secrets). Dashboards have to be ConfigMaps in `monitoring`, which is where they live anyway. |
| Grafana admin password from a `SopsSecret` (`admin.existingSecret`) | Chart-generated random password | The chart generates it with Helm `lookup`, which ArgoCD's `helm template` cannot run, so the password and the app's sync status would change on every render. |
| cert-manager for the prometheus-operator webhook certificate | Chart's Helm hook Jobs (`kube-webhook-certgen`) | Hook Jobs are re-run by ArgoCD on every sync. cert-manager is already in the cluster and keeps the certificate renewed. |
| sops-secrets-operator (decrypt in the cluster) | KSOPS / helm-secrets plugins in ArgoCD's repo-server | Follows ArgoCD's recommendation of destination-cluster secret management: ArgoCD only sees encrypted resources. Needs no changes to the ArgoCD installation (a custom repo-server image or plugin sidecar). |
| ArgoCD manages itself (`apps/argocd.yaml`), from a kustomization over the upstream `install.yaml` | Installed once by `make up` and upgraded by hand; the official Helm chart | Installed by hand, the running version drifted from the pinned one (v3.5.5 running, v3.5.6 in Git) and Renovate bumps never reached the cluster. Self-managed, a merged bump upgrades ArgoCD and `selfHeal` reverts manual edits to it. Kustomize keeps the upstream manifest that `make up` already used, so the bootstrap and the Application render the same objects (switching to the chart would change labels and immutable selectors); settings go in as patches. `ServerSideApply=true` because the ApplicationSet CRD is too large for client-side apply. No resources-finalizer: deleting the Application orphans ArgoCD instead of uninstalling it. |
| Retry for dependent apps | Sync waves between Applications | Waves on `Application` resources need a custom health check in `argocd-cm`. Retrying is simpler and self-healing. |
| HTTP → HTTPS redirect on Traefik's `web` entrypoint | `redirectScheme` middleware per Ingress | Secure by default: no app can forget it, and port 80 never serves content. Permanent redirect: `301` for `GET`, `308` (keeps the method) for redirected API calls. |
| Vaultwarden from plain manifests | Community Helm chart | No official chart, and it is a single container: writing the StatefulSet, PVC and Ingress by hand shows every piece. Renovate already covers images in `manifests/`. |
| Vaultwarden as a StatefulSet | Deployment with `strategy: Recreate` | `Recreate` only applies to rollouts; when a pod is deleted the ReplicaSet starts a replacement immediately, so two pods briefly share the SQLite volume. The StatefulSet guarantees at most one. |
| Existing PVC as a plain volume | `volumeClaimTemplates` | A template would create a new, empty claim owned by the StatefulSet controller instead of ArgoCD. One SQLite replica never needs a claim per pod. |
| Vaultwarden `ADMIN_TOKEN` as an Argon2id hash | Plain-text token | A Secret is readable by anyone allowed to get Secrets in the namespace; with a hash, leaking it does not leak the password. Argon2id is memory-hard, which makes brute-forcing expensive. |
| Gitea from the official Helm chart | Plain manifests, as for Vaultwarden | Gitea needs more wiring (init containers rendering `app.ini`, admin user bootstrap), which the chart maintains. Its own resources (the admin `SopsSecret`) live in the companion app `gitea-secrets`, like `monitoring` next to kube-prometheus-stack. |
| Gitea on SQLite, sessions in the database, cache in memory, queues in LevelDB | Chart defaults: PostgreSQL HA and a Valkey cluster | Single-user lab: one pod and one volume instead of several stateful pods. Moving to PostgreSQL later is a database migration, not a redesign. |
| Gitea as the chart's Deployment with `strategy: Recreate` | StatefulSet (as for Vaultwarden) | The chart does not offer a StatefulSet. `Recreate` covers rollouts; a deleted or evicted pod can still overlap its replacement for a few seconds on the same volume, which holds SQLite, LevelDB queues, repositories and `app.ini`. The new pod cannot take the LevelDB lock and restarts until the old one is gone. Accepted for a single-user lab. |
| Gitea PVC annotated `argocd.argoproj.io/sync-options: Delete=false` | PVC declared in Git, as for Vaultwarden | The chart creates the PVC, so a release that renamed it would make ArgoCD prune it (and local-path delete the data). The annotation keeps the chart's own PVC while telling ArgoCD never to delete it. |
| Service SLIs from Traefik metrics (ServiceMonitor labelled `release: kube-prometheus-stack`) | Per-app exporters | Traefik sees every request at the edge, so request rate, status codes and latency come for every app without touching them; Vaultwarden has no Prometheus endpoint anyway. kube-prometheus-stack's Prometheus only selects ServiceMonitors with that label (`serviceMonitorSelectorNilUsesHelmValues`). `honorLabels` keeps Traefik's own `service` label (the backend) instead of renaming it to `exported_service`. |
| Grafana dashboards as JSON in ConfigMaps (`manifests/monitoring/dashboard-*.yaml`, label `grafana_dashboard: "1"`) | Building dashboards in the UI, Grafana Operator | Dashboards survive `make destroy && make up` and are reviewed in PRs like any other config. The chart's sidecar already loads them, so no extra component is needed. Provisioned dashboards cannot be saved from the UI: edit the JSON in Git. |
| Availability SLO (99% non-5xx over 30 days, per Traefik service) with multi-window, multi-burn-rate alerts (`manifests/monitoring/slo-availability.yaml`) | Threshold alerts ("error rate > X% for 5 minutes"), Sloth/Pyrra to generate the rules | Burn-rate alerts fire on what matters (will the SLO be missed?) and stop soon after recovery; thresholds page on short blips and miss slow leaks. The rules are few enough to write by hand, which shows how a generator would build them. The `PrometheusRule` needs `release: kube-prometheus-stack` (`ruleSelector`). Lab caveats: no minimum request count (one 5xx at very low traffic can fire), no persistent Prometheus storage, and no Alertmanager receiver yet. |
| Latency SLO (99% of HTTP requests within 300 ms, `manifests/monitoring/slo-latency.yaml`), with `protocol="http"` | All protocols, or an interpolated threshold such as 200 ms | Traefik records a websocket or SSE request's duration as its whole connection, so one open Grafana tab would count as a very slow request and could fire the alert. The threshold is a histogram bucket boundary (0.1, 0.3, 1.2, 5 s by default), so requests are counted exactly rather than estimated. |
| Alert rules unit tested with `promtool test rules` in CI (`tests/prometheus/`) | Only checking the syntax, breaking an app to see the alert fire | An alert that never fires looks the same as a healthy service, so simulated series assert when each alert fires and clears without touching the cluster. Each alert is "branch A or branch B" and a constantly failing service fires both, so the tests isolate each branch. `group_eval_order` is required: promtool evaluates groups in random order otherwise, which makes values in annotations flaky. |
| Gitea clone over HTTPS only | SSH through a new host port | kind-specific: SSH would need another `extraPortMappings` entry (cluster rebuild) or a TCP route in Traefik. HTTPS reuses the existing ingress and TLS. |

## 13. Failure modes and recovery

| Scenario | Behaviour | Recovery |
|---|---|---|
| Someone edits a resource with `kubectl` | ArgoCD reverts it (`selfHeal`) | None needed |
| A file is deleted from `apps/` | The app and its resources are pruned | Restore the file via Git |
| Host reboot | Port-forwards stop; once Docker runs, it restarts the nodes with the same fixed addresses and the pods come back by themselves | None needed; `make check-network` waits for the start and verifies it |
| Pods with addresses from another node's range (`make check-network` recommends the repair) | DNS and all sites time out while ArgoCD shows everything `Healthy`, see [section 3](#node-addresses-and-host-reboots) | `make pin-node-ips` |
| Node containers stopped after a reboot | The API server or some pods are unavailable | `docker start` with the nodes `make check-network` names, or `make destroy && make up` |
| Cluster is destroyed | All in-cluster state is lost | `make up` rebuilds everything from Git |
| Bad commit breaks an app | App becomes `Degraded` or `OutOfSync` | `git revert` and push |
| Vaultwarden pod deleted or restarted | `vaultwarden-0` is recreated on the same node with the same volume; data is kept | None needed |
| Node holding the Vaultwarden volume is lost | Pod cannot be rescheduled elsewhere; local data is gone | Restore from backup (not implemented yet) |
| Gitea pod deleted or evicted | The Deployment starts a replacement at once; it restarts a few times (LevelDB lock) until the old pod is gone, then runs on the same volume | None needed |
| Node holding the Gitea volume is lost | Pod cannot be rescheduled elsewhere; repositories are gone | Restore from backup (not implemented yet) |
| A Secret consumed as env vars is rotated | Running pods keep the old value until they restart | `kubectl rollout restart` (no declared state changes, so ArgoCD does not revert it) |

State that is **not** stored in Git (application data, persistent volumes) is lost when the cluster is destroyed. Vaultwarden and Gitea only hold test data until backups are in place.

## 14. Security considerations

How a secret gets from Git into a pod:

```mermaid
flowchart LR
    ME[Me: sops -e -i] -->|encrypted SopsSecret| GIT[(Git<br/>*.sops.yaml)]
    GIT -->|synced as-is, still encrypted| ARGO[ArgoCD]
    ARGO --> SS[SopsSecret resource]
    KEY[Secret sops-age-key<br/>loaded by make up] --> OP[sops-secrets-operator]
    SS --> OP
    OP -->|decrypts, creates| SEC[Kubernetes Secret]
    SEC --> POD[Pod: env vars / existingSecret]
```

Current state and planned improvements:

- The ArgoCD initial admin password should be changed and the initial secret removed.
- ArgoCD UI is only reachable through a local `port-forward`; it is not exposed.
- Secrets are stored in the repo only encrypted with SOPS + age, as `SopsSecret` resources. sops-secrets-operator decrypts them in the cluster, so plain-text values never pass through ArgoCD (repo-server, cache or Redis).
- The age private key is the "secret zero": it cannot be in Git because it protects everything else. It stays on the host and `make up` loads it into the Secret `sops-age-key`. Anyone who can read that Secret can decrypt every secret in the repo.
- Supply chain: every chart, CLI tool and the ArgoCD manifest are pinned to exact versions, and GitHub Actions to commit digests. CI validates (`kubeconform`) and scans (Trivy) the rendered manifests on every PR.
- Renovate proposes version bumps as pull requests, so every update goes through the same CI checks before it reaches `main`. New releases must be at least 3 days old (`minimumReleaseAge`), which leaves time for a compromised release to be detected and pulled before it is proposed.

## 15. Planned evolution

1. Pin all versions and add Renovate (done).
2. Add CI validation: `yamllint`, `kubeconform`, Trivy, `promtool` rule tests (done).
3. Add cert-manager and TLS (done).
4. Add kube-prometheus-stack for metrics, dashboards and alerting (done).
5. Add SOPS + age for secrets (done).
6. Deploy real applications: Vaultwarden and Gitea (done); backups for stateful apps (postponed).
7. Dashboards, alerts and SLOs from Traefik metrics (done).
8. Phase 2: move to a multi-VM k3s cluster provisioned with Terraform (libvirt) and configured with Ansible, keeping the same GitOps repo.
