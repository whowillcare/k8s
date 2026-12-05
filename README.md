# Kubernetes & K3s Platform Management Suite

A declarative, resilient, and enterprise-grade Kubernetes and K3s platform automation system. Designed for bare-metal, private-cloud, and homelab environments with hardware-aware provisioning, distributed block storage, private container registry management, dual-zone ingress routing, and developer-friendly CLI workflows.

---

## 1. Architectural & Implementation Documents

All agent artifacts, skills, and engineering specifications reside in `./.agents/`:

| Specification Document | Focus Modules | Key Capabilities |
| :--- | :--- | :--- |
| [Master Implementation Plan](./.agents/artifacts/00_MASTER_IMPLEMENTATION_PLAN.md) | **Overview & Architecture** | Complete system blueprint, phasing, and technology stack |
| [Cluster Setup & Node Prep](./.agents/artifacts/01_SETUP_PIPELINE_SPEC.md) | **a.1, a.2, a.3** | Node discovery, hardware probe, K8s vs K3s recommendation, SSH/sudoers, containerd, sysctl |
| [Storage, Registry & Ingress](./.agents/artifacts/02_STORAGE_REGISTRY_INGRESS_SPEC.md) | **b.1, b.2, b.3** | Longhorn StorageClass, Harbor/Registry v2 with pruning & GC, NGINX mTLS & IP whitelist dual-zone |
| [Helper Tools, Build & Deploy](./.agents/artifacts/03_HELPER_BUILD_DEPLOY_SPEC.md) | **b.4, b.5, c.1** | Regex pod operations, node OS exec, SemVer image build & push, Kustomize git/folder rollout |
| [Platform Operations Skill](./.agents/skills/k8s-platform-ops/SKILL.md) | **Agent Capabilities** | Runbooks and procedures for Antigravity AI agents |

---

## 2. Repository Layout

```
./
├── .agents/                                # Agent customisations, artifacts & skills
│   ├── artifacts/                          # Technical architecture specifications
│   │   ├── 00_MASTER_IMPLEMENTATION_PLAN.md
│   │   ├── 01_SETUP_PIPELINE_SPEC.md
│   │   ├── 02_STORAGE_REGISTRY_INGRESS_SPEC.md
│   │   └── 03_HELPER_BUILD_DEPLOY_SPEC.md
│   └── skills/                             # Custom agent skills
│       └── k8s-platform-ops/
│           └── SKILL.md
├── config/                                 # Configuration templates & environments
│   ├── nodes.env.example                   # Node inventory, SSH access, CIDR subnets
│   ├── dns.env.example                     # Cloudflare API token, domain, tunnel & ACME email
│   └── backup.env.example                  # Optional K8s + Longhorn backup schedule & target
├── manifests/                              # Declarative K8s manifests
│   ├── base/                               # Longhorn, Registry, F5 NGINX Ingress, Cert-manager
│   ├── cert-manager/                       # ACME ClusterIssuers (HTTP-01 & DNS-01) & TLS Ingresses
│   └── overlays/                           # Private management & public web overlays
├── scripts/                                # Platform automation scripts
│   ├── setup/                              # Provisioning and node preparation
│   ├── storage/                            # Longhorn deployment & health checks
│   ├── backup/                             # Pluggable scheduled K8s & Longhorn backup/restore
│   ├── registry/                           # Registry deployment & image pruner/GC
│   ├── ingress/                            # F5 NGINX Ingress, Dual-Zone mTLS/IP ACL, ACME & Cloudflare Tunnel
│   ├── helper/                             # Regex pod operations (logs, exec, cp) & node SSH runner
│   ├── build/                              # Container image builder & SemVer bumper (package.yaml)
│   └── deploy/                             # Kustomize/Helm rollout, tunnel expose & undeploy engine
└── bin/                                    # Unified CLI wrapper
    └── k8s-ctl
```

---

## 3. High-Level Feature Overview

### a. Automated Node Discovery & Provisioning
- **Node Discovery**: Reads `./config/nodes.env` or falls back to an interactive onboarding wizard.
- **Hardware Probes**: Inspects CPU architecture, core count, available RAM, disk throughput, OS distribution, and kernel version.
- **Engine Recommendation (K8s vs K3s)**: Dynamically calculates node capabilities (RAM < 4GB or CPU < 2 cores -> recommends **K3s**; RAM >= 8GB multi-node -> recommends **Standard K8s**).
- **Access Setup**: Auto-configures Ed25519 SSH keys and sets up `/etc/sudoers.d/99-k8s-admin` for passwordless sudo.
- **OS Hardening**: Configures swap deactivation, kernel modules (`overlay`, `br_netfilter`, `iscsi_tcp`), sysctl network parameters, and `containerd` with `SystemdCgroup = true`.

### b. Storage, Registry, & Networking Infrastructure
- **Distributed Block Storage**: Deploys **Longhorn** with dynamic `StorageClass` provisioning, pre-flight dependency checks (`iscsid`, `nfs-common`), and multi-replica or single-node profiles.
- **Local Container Registry**: Supports **Harbor** or lightweight **Docker Registry v2**, with node-level certificate trust and an automated image pruner/garbage collection utility.
- **Dual-Zone NGINX Ingress**:
  - **Zone 1 (Private Management)**: Client certificate verification (mTLS) and IP CIDR whitelisting protecting internal dashboards (Longhorn UI, Harbor, Monitoring).
  - **Zone 2 (Public Web)**: Domain-based virtual hosting with automated SSL/TLS certificates via **cert-manager** (Let's Encrypt).

### c. Helper CLI, Build & Deployment Workflows
- **Regex Pod Helper (`k8s-ctl pod`)**: Execute commands, inspect logs, or copy files/directories across namespaces using regular expressions.
  - Supported actions: `logs`, `exec`, `cp` (copy in/out), `describe`, `restart`, `delete`.
  - 0 matches: Clear diagnostic error.
  - 1 match: Instant execution without prompts.
  - Multiple matches: Interactive numbered selection menu (or parallel execution with `-a`).
- **Worker Node OS Exec**: Run OS-level commands over SSH across worker or control-plane nodes in parallel.
- **Container Build & SemVer Engine**: Discovers Dockerfiles, parses multi-target `package.yaml` directives, automatically bumps semantic versions or git-commit tags, and pushes to the local registry.
- **Declarative Deploy Engine (Kustomize, Helm & Cloudflare Tunnel)**: Deploys local folders or remote Git repositories (cloned to `./.cache/repos/`), supports **on-demand** image builds (`build.on_demand: true`), deploys via **Kustomize** or **Helm** (`deploy.type: helm`), optionally enables `cloudflared` and exposes internal ClusterIP services via **Cloudflare Tunnel + DNS** (`k8s-ctl tunnel`), and performs clean undeployment (`k8s-ctl undeploy`).

---

## 4. Operational Quickstart (`./bin/k8s-ctl`)

The entire platform is orchestrated through the unified `./bin/k8s-ctl` entrypoint:

```bash
# 1. Node Discovery, Telemetry, and Sizing Recommendation (a.1)
./bin/k8s-ctl setup discovery

# 2. Remote Node Access & Passwordless Sudo Setup (a.2)
./bin/k8s-ctl setup access

# 3. Kernel Modules, Sysctl, Swap Off, and Containerd (a.3)
./bin/k8s-ctl setup prereqs

# 4. Bootstrap Cluster Engine (K8s or K3s)
./bin/k8s-ctl setup bootstrap

# 5. Deploy Storage, Registry, and Dual-Zone Ingress (b.1, b.2, b.3)
./bin/k8s-ctl storage deploy
./bin/k8s-ctl registry deploy
./bin/k8s-ctl ingress deploy
./bin/k8s-ctl ingress zones

# 6. Configure Let's Encrypt ACME ClusterIssuers (cert-manager)
./bin/k8s-ctl ingress acme --email ops@example.com

# 7. Generate Authorized mTLS Client Certificate for Private Management UI
./bin/k8s-ctl ingress client-cert admin

# 8. Regex Pod Operations (logs, exec, cp) (b.4)
./bin/k8s-ctl pod logs -n default "api-.*"
./bin/k8s-ctl pod exec -n default "redis.*" -- sh
./bin/k8s-ctl pod cp "spider.*" in ./local-config.json /app/config.json -n default
./bin/k8s-ctl pod cp "spider.*" out /var/log/app.log ./local-app.log -n default
./bin/k8s-ctl pod logs -n production -a "worker-.*" -f

# 9. OS-Level Commands on Nodes (b.4)
./bin/k8s-ctl node exec --workers -- "df -h /var/lib/longhorn"

# 10. Build, Bump SemVer, and Push Container Image (b.5)
./bin/k8s-ctl build ./examples/instance2-local-build --bump patch

# 11. Declarative Application Deployment & Undeployment (Kustomize / Helm / Tunnel) (c.1)
./bin/k8s-ctl deploy ./examples/instance2-local-build --overlay local --build
./bin/k8s-ctl undeploy ./examples/instance2-local-build --overlay local

# 12. On-Demand Build + Helm + Cloudflare Tunnel & DNS (uses ./config/dns.env)
./bin/k8s-ctl tunnel check
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel
./bin/k8s-ctl tunnel status
./bin/k8s-ctl undeploy ./examples/instance3-helm-cloudflare-tunnel

# 13. Expose / Modify / Remove a Running Service Directly to DNS
./bin/k8s-ctl expose my-service app.example.com -n default
./bin/k8s-ctl expose modify app.example.com --to-dns v2.example.com --port 8080
./bin/k8s-ctl expose remove v2.example.com
```

---

## 5. Automated TLS & ACME Certificate Management (Let's Encrypt)

Cert-manager is deployed automatically with Ingress-NGINX under the `cert-manager` namespace. It natively automates certificate request, challenge validation, issuance, and renewal 30 days prior to expiry.

### 5.1 Setting Up ClusterIssuers

Configure Let's Encrypt ACME ClusterIssuers using `./bin/k8s-ctl ingress acme`:

```bash
# 1. Deploy both Let's Encrypt Staging and Production ClusterIssuers (HTTP-01 solver)
#    (Automatically reads ACME_EMAIL & CF_API_TOKEN from ./config/dns.env if present)
./bin/k8s-ctl ingress acme --email admin@example.com

# 2. Deploy Cloudflare DNS-01 ClusterIssuer (enables wildcard *.example.com & private cluster certs)
./bin/k8s-ctl ingress acme --email admin@example.com --dns-cf-token "YOUR_CLOUDFLARE_API_TOKEN"
# Or using ./config/dns.env directly:
./bin/k8s-ctl ingress acme

# 3. Check status of ClusterIssuers, active Certificates, Orders, and Challenges
./bin/k8s-ctl ingress acme --status
```

### 5.1b Cloudflare Tunnel & DNS Automation (`./config/dns.env`)

Create `./config/dns.env` from `./config/dns.env.example` (`chmod 600 ./config/dns.env`) with `CF_API_TOKEN`, `CF_DOMAIN`, and optional `CF_TUNNEL_NAME`. Then manage tunnels and DNS records directly or declaratively via `package.yaml`:

```bash
./bin/k8s-ctl tunnel check
./bin/k8s-ctl tunnel init
./bin/k8s-ctl expose app-svc app.example.com -n default
./bin/k8s-ctl expose modify app.example.com --to-dns v2.example.com --port 8080
./bin/k8s-ctl expose list
./bin/k8s-ctl expose remove v2.example.com
```

### 5.2 Enabling Automated TLS on Ingress (Recommended)

To automatically generate and attach a Let's Encrypt TLS certificate to any service, add the `cert-manager.io/cluster-issuer` annotation and define `spec.tls` in your Ingress manifest:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web-app-ingress
  namespace: default
  annotations:
    # Trigger cert-manager ACME automation
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
    # Force HTTPS redirect
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
spec:
  ingressClassName: "nginx"
  tls:
  - hosts:
    - app.example.com
    secretName: app-example-tls   # cert-manager writes the signed cert & private key here
  rules:
  - host: app.example.com
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: web-app-service
            port:
              number: 80
```

### 5.3 Standalone `Certificate` Resource (Wildcard / Non-HTTP Workloads)

For wildcard domains (`*.example.com`) or services not fronted by Ingress-NGINX:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: wildcard-example-com
  namespace: default
spec:
  secretName: wildcard-example-tls
  issuerRef:
    name: letsencrypt-dns-prod
    kind: ClusterIssuer
  dnsNames:
  - "example.com"
  - "*.example.com"
```

### 5.4 Troubleshooting & Verification

Inspect certificate issuance progression and challenge states:

```bash
# Check if Certificate is Ready: True
kubectl get certificate -A

# If Ready is False, inspect the CertificateRequest, Order, and Challenge:
kubectl describe certificate <cert-name> -n <namespace>
kubectl get orders,challenges -A
kubectl describe challenge <challenge-name> -n <namespace>
```

---

## 6. Optional Pluggable Backup & Restore (K8s Config + Longhorn)

Configure `./config/backup.env` from `./config/backup.env.example` (supports optional AES-256 encryption, self-contained `--include-pvc-data` tarballs, or native Longhorn S3/NFS/CIFS `BackupTarget` + `RecurringJob` schedules):

```bash
# 1. Plug in scheduled backups (host-cron or in-cluster k8s-cronjob + optional Longhorn target)
./bin/k8s-ctl backup init --scheduler host-cron --schedule "0 2 * * *" --include-pvc-data

# 2. Run an immediate backup (add --include-helm-secrets --include-local-config for full fresh-cluster DR)
./bin/k8s-ctl backup run --include-pvc-data --include-helm-secrets --include-local-config --encrypt

# 3. Inspect or list backups
./bin/k8s-ctl backup list
./bin/k8s-ctl backup inspect latest

# 4. Dry-run or full restore (auto-rewrites old private registry IPs, preserves existing StorageClasses)
./bin/k8s-ctl backup restore latest --dry-run
./bin/k8s-ctl backup restore ./backups/k8s-backup-20261204-020000.tar.gz --restore-local-config --yes

# 5. Unplug / disable scheduled backups cleanly
./bin/k8s-ctl backup disable
```


