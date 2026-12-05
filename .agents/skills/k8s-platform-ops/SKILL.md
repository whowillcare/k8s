---
name: k8s-platform-ops
description: Comprehensive operational runbook and execution workflows for bare-metal / private-cloud Kubernetes and K3s platform management, including node provisioning, storage, registry pruning, dual-zone ingress, regex pod troubleshooting, image builds, and Kustomize rollouts.
---

# Kubernetes & K3s Platform Operations Skill

## 1. Overview & Capability Map
This skill equips agents and DevOps operators with standardized procedures for deploying, maintaining, and operating the hybrid Kubernetes/K3s platform established in this repository.

All specifications, architectural blueprints, and operational artifacts are consolidated within `./.agents/artifacts/`.

### Subsystems Covered
- **Cluster Bootstrap & Node Sizing**: `./.agents/artifacts/01_SETUP_PIPELINE_SPEC.md`
- **Storage, Registry & Ingress Security**: `./.agents/artifacts/02_STORAGE_REGISTRY_INGRESS_SPEC.md`
- **Helper CLI, Builds & GitOps Deployments**: `./.agents/artifacts/03_HELPER_BUILD_DEPLOY_SPEC.md`

---

## 2. Platform Architecture Guidelines

1. **Hardware-Informed Engine Selection**:
   - Always run pre-flight node discovery and diagnostics before deciding between K8s and K3s.
   - Nodes with `< 4 GB RAM` or `< 2 cores` should run **K3s**.
   - Multi-node clusters with `>= 8 GB RAM` and `>= 4 cores` should run **K8s (Kubeadm)**.
2. **Access Isolation**:
   - Management dashboards (Longhorn, Registry, Prometheus) are strictly isolated to **Zone 1 (Private Management)** with client mTLS verification and IP CIDR restrictions.
   - Public applications reside in **Zone 2 (Public Web)** managed via standard Ingress rules and `cert-manager`.
3. **Storage Resilience**:
   - Longhorn is the default `StorageClass`. Ensure `iscsid` is enabled and active before provisioning persistent volumes.
4. **Registry Maintenance & Portable Configuration Inheritance**:
   - Registries accumulate untagged manifests. Regular pruning and garbage collection must be invoked to avoid node disk exhaustion.
   - **Never hardcode personal data or environment-specific values in tracked scripts, Helm `values.yaml`, or K8s manifests**:
     - Always inherit registry host/port, NodePorts, domains, and credentials dynamically from `./config/nodes.env`, `./config/dns.env`, Kubernetes API discovery, or environment overrides — never hardcode personal domains, LAN IPs, or default passwords.
     - Helm charts must use a relative `image.repository` (e.g., `library/<app>`) and `global.imageRegistry: ""` resolved via a template helper (`tunnel-demo.image` pattern). `k8s-ctl deploy` automatically injects `--set global.imageRegistry=${REGISTRY_HOST}:${REGISTRY_PORT}` from `./config/nodes.env`.
     - Kustomize manifests must use generic image placeholders (e.g., `<app>:latest`), overridden dynamically at deploy time.

---

## 3. Operational CLI Workflows (`./bin/k8s-ctl`)

### 3.1 Node Operations, Scaling & Probes
```bash
# Configure dedicated manager node (enforces NoSchedule taint & installs admin tools)
./bin/k8s-ctl setup manager local
./bin/k8s-ctl setup manager 192.168.1.101

# Expand cluster: Provision and join a worker or dual-role node
./bin/k8s-ctl node add 192.168.1.104:k8s-worker-03:worker
./bin/k8s-ctl node add 192.168.1.105:k8s-dual-02:dual

# Shrink cluster: Safely cordon, drain, reset, and decommission a node
./bin/k8s-ctl node remove k8s-worker-03

# List nodes & synchronize inventory with ./config/nodes.env
./bin/k8s-ctl node list

# Run arbitrary OS command across all worker nodes
./bin/k8s-ctl node exec --workers -- "uptime"

# Run OS command on specific node matched by regex
./bin/k8s-ctl node exec "worker-01" -- "free -h"
```

### 3.2 Regex Pod Troubleshooting & Multi-Namespace Operations
```bash
# 1. Stream logs (matches single pod automatically, or presents interactive menu if multiple)
./bin/k8s-ctl pod logs -n default "api-gateway.*"

# 2. Namespace regex matching: target across namespaces matching a pattern
./bin/k8s-ctl pod logs -n "spider.*" "parser.*"

# 3. Batch execute across ALL matching pods in multiple namespaces with -a
./bin/k8s-ctl pod logs -n "mariadb.*" -a --tail 50

# 4. Open interactive shell into matching pod across any namespace
./bin/k8s-ctl pod exec -n ".*" "redis.*" -- sh

# 5. Copy files in or out from matching pod (supports in/out or :path syntax)
./bin/k8s-ctl pod cp -n "spider.*" "parser.*" out /var/log/app.log ./local-app.log
./bin/k8s-ctl pod cp -n default "instance.*" in ./config.json /app/config.json
```


### 3.3 Container Build & Packaging Directives (`package.yaml`)
```bash
# Build image from directory (fallback rule: checks Dockerfile, bumps version, and pushes)
./bin/k8s-ctl build ./apps/user-service --bump patch --push

# Build single or multi-image targets declaratively via package.yaml
# (supports local relative locations or remote git repositories with branch)
./bin/k8s-ctl build ./examples/instance2-local-build --push
```

### 3.4 Declarative Deployment & Undeployment via Kustomize / Helm / Tunnel
```bash
# Deploy local folder with auto-build and production overlay (Kustomize)
./bin/k8s-ctl deploy ./apps/user-service --overlay prod --build

# Deploy Helm chart with on-demand build & Cloudflare Tunnel + DNS (reads ./config/dns.env)
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel --hostname demo.example.com

# Deploy database (PostgreSQL with Longhorn RWO volume & ConfigMap init script)
./bin/k8s-ctl deploy ./examples/database-postgresql

# Verify database connection and storage persistence
./examples/database-postgresql/test_connection.sh

# Deploy remote Git repository
./bin/k8s-ctl deploy https://github.com/myorg/web-frontend.git --overlay staging

# Declarative undeploy (cleanly removes Kustomize/Helm resources and Tunnel routes/DNS)
./bin/k8s-ctl undeploy ./examples/instance3-helm-cloudflare-tunnel
./bin/k8s-ctl undeploy ./examples/database-postgresql
./bin/k8s-ctl undeploy https://github.com/myorg/web-frontend.git --overlay staging
```

### 3.5 Container Registry Management & Storage Maintenance
```bash
# 1. View all repositories and image tags
./bin/k8s-ctl registry list

# 2. Inspect registry disk usage, storage capacity, and pod status
./bin/k8s-ctl registry info

# 3. View Web UI URLs (Ingress domain & NodePort)
./bin/k8s-ctl registry ui

# 4. Delete an individual image tag
./bin/k8s-ctl registry delete library/instance2-local-build:v0.1.2

# 5. Automatically prune old images (keep newest N tags per repo)
./bin/k8s-ctl registry prune -k 3

# 6. Reclaim physical Longhorn disk storage blocks (Garbage Collection)
./bin/k8s-ctl registry gc
```

---

## 4. Ingress Access Control & Dual-Zone Web Services
```bash
# List all Ingresses, mapped domains, mTLS and IP whitelists
./bin/k8s-ctl ingress acl list

# Inspect detailed security policies on a specific Ingress
./bin/k8s-ctl ingress acl get <ingress-name> -n <namespace>

# Add / Remove IP CIDRs from live Ingress whitelist
./bin/k8s-ctl ingress acl add-ip <ingress-name> 192.168.1.150/32 -n <namespace>
./bin/k8s-ctl ingress acl remove-ip <ingress-name> 10.0.0.0/8 -n <namespace>

# Toggle client mTLS enforcement
./bin/k8s-ctl ingress acl set-mtls <ingress-name> <on|off> -n <namespace>

# Configure Let's Encrypt ACME ClusterIssuers (HTTP-01 & DNS-01; auto-reads ./config/dns.env)
./bin/k8s-ctl ingress acme --email ops@example.com
./bin/k8s-ctl ingress acme --email ops@example.com --dns-cf-token "cf-api-token"
./bin/k8s-ctl ingress acme --status

# Manage Cloudflare Tunnel (cloudflared) & DNS CNAME automation (reads ./config/dns.env)
./bin/k8s-ctl tunnel check
./bin/k8s-ctl tunnel init
./bin/k8s-ctl tunnel status

# Expose / Modify / Remove a running K8s Service directly to Cloudflare DNS
./bin/k8s-ctl expose <svc-name> <fqdn> -n <namespace>
./bin/k8s-ctl expose modify <fqdn> --to-dns <new-fqdn> --port 8080
./bin/k8s-ctl expose remove <fqdn>
./bin/k8s-ctl expose list

# Optional Pluggable Backup & Restore (K8s Configuration + Longhorn Storage, reads ./config/backup.env)
./bin/k8s-ctl backup init --scheduler host-cron --schedule "0 2 * * *" --include-pvc-data
./bin/k8s-ctl backup run --include-pvc-data --include-helm-secrets --include-local-config --encrypt
./bin/k8s-ctl backup inspect latest
./bin/k8s-ctl backup restore latest --dry-run
./bin/k8s-ctl backup restore latest --restore-local-config --yes
./bin/k8s-ctl backup disable
./bin/k8s-ctl backup status
```

---

## 5. Key Relative Paths Reference
- Node Inventory: `./config/nodes.env`
- DNS & Cloudflare Env: `./config/dns.env` (template: `./config/dns.env.example`)
- Backup & Restore Env: `./config/backup.env` (template: `./config/backup.env.example`)
- Platform Config: `./config/cluster.config.yaml`
- Longhorn Manifests: `./manifests/base/longhorn/`
- Registry Manifests: `./manifests/base/registry/`
- Ingress Overlays: `./manifests/overlays/`
- Example Services: `./examples/`
- Platform Helper CLI: `./bin/k8s-ctl`

