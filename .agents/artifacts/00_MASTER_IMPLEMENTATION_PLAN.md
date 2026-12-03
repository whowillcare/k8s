# Kubernetes & K3s Platform Automation System
## Master Architecture & Implementation Plan

> **Document Status**: Draft Proposal / For Review & Discussion  
> **Document Location**: `./.agents/artifacts/00_MASTER_IMPLEMENTATION_PLAN.md`  
> **Target Audience**: Infrastructure Engineers, System Architects, DevOps Operators  

---

### 1. Executive Summary & Project Objectives

This project provides an automated, resilient, and enterprise-grade Kubernetes / K3s platform management suite. It bridges bare-metal / private-cloud infrastructure with modern cloud-native workflows, providing end-to-end capabilities from hardware probing and node provisioning to storage, private registry, dual-zone ingress routing, developer helper utilities, image building, and declarative GitOps-style deployments.

```
+-----------------------------------------------------------------------------------+
|                           Unified Management CLI (k8s-ctl)                        |
+-------------------+--------------------+--------------------+---------------------+
|   A. Setup Core   |   B. Platform Core |    C. Dev & Ops    |  D. App Delivery    |
| (a.1, a.2, a.3)   |  (b.1, b.2, b.3)   |    (b.4, b.5)      |       (c.1)         |
+-------------------+--------------------+--------------------+---------------------+
| - Node Discovery  | - Longhorn Storage | - Regex Pod Helper | - Folder / Git Sync |
| - Hardware Probes | - Local Harbor/Reg |   (exec/log/menu)  | - Image Build Check |
| - K8s vs K3s Calc | - Registry Pruning | - Node OS Exec     | - Kustomize Engine  |
| - SSH/Sudo Setup  | - NGINX Dual-Zone  | - Container Build  | - Rollout Health    |
| - OS / CRI Tuning |   (mTLS/Whitelist) | - SemVer Versioner | - Rollback Logic    |
+-------------------+--------------------+--------------------+---------------------+
```

---

### 2. Project Directory Structure

All agent artifacts, skills, and configuration specifications reside in a unified layout adhering to workspace standards:

```
./
|-- .agents/                                # Agent customisations, artifacts & skills
|   |-- artifacts/                          # Architecture blueprints & technical specs
|   |   |-- 00_MASTER_IMPLEMENTATION_PLAN.md# (This master plan)
|   |   |-- 01_SETUP_PIPELINE_SPEC.md       # Hardware probes, SSH/sudo, K8s vs K3s
|   |   |-- 02_STORAGE_REGISTRY_INGRESS_SPEC.md # Longhorn, Harbor/Pruning, NGINX Dual-Zone
|   |   `-- 03_HELPER_BUILD_DEPLOY_SPEC.md  # CLI Helper, Regex Pod Ops, Build & Deploy
|   `-- skills/                             # Custom agent skills for platform operations
|       `-- k8s-platform-ops/
|           `-- SKILL.md                    # Agent operational procedures & runbooks
|-- config/                                 # Declarative configuration & environment files
|   |-- nodes.env.example                   # Node inventory, credentials, network CIDRs
|   `-- cluster.config.yaml                 # High-level declarative platform spec
|-- manifests/                              # Declarative Kubernetes manifests (Kustomize)
|   |-- base/
|   |   |-- longhorn/                       # Longhorn distributed storage manifests
|   |   |-- registry/                       # Harbor / lightweight Docker registry v2
|   |   |-- ingress-nginx/                  # NGINX ingress controller manifests
|   |   `-- cert-manager/                   # Automated TLS & CA certificate manager
|   `-- overlays/
|       |-- private-mgmt/                   # Ingress rules with mTLS / IP whitelisting
|       `-- public-web/                     # Ingress rules for public-facing FQDNs
|-- scripts/                                # Modular implementation scripts (Phase 2)
|   |-- setup/                              # Provisioning, OS tuning, cluster init
|   |-- helper/                             # Interactive regex pod operations & node exec
|   |-- build/                              # Container image build & SemVer tagging
|   `-- deploy/                             # Kustomize rollout engine & git sync
|-- bin/                                    # Entrypoint CLI wrapper (e.g., ./bin/k8s-ctl)
`-- README.md                               # Project quickstart & documentation index
```

---

### 3. Core Functional Modules

#### Module A: Node Preparation & Cluster Bootstrapping (a.1, a.2, a.3)
1. **Node Discovery & Interactive Onboarding**:
   - Reads `./config/nodes.env` for target control-plane and worker node definitions.
   - If missing or unconfigured, triggers an interactive CLI wizard that collects hostnames, IP addresses, SSH ports, and user credentials, persisting them back to `./config/nodes.env`.
2. **Hardware & Resource Probing**:
   - Executes remote non-destructive system diagnostics across all target nodes.
   - Collects CPU architecture (`x86_64`, `aarch64`), core count, RAM capacity, root and data disk performance/type (`ext4`, `xfs`, NVMe/SSD), OS distribution (Ubuntu, Debian, RHEL/Rocky), and kernel version.
3. **Engine Recommendation Engine (K8s vs K3s)**:
   - Evaluates collected telemetry against resource criteria:
     - **Recommend K3s**: Node RAM < 4 GB, CPU < 2 cores, single-node or edge/homelab setups, desire for low control-plane footprint (~500MB).
     - **Recommend Standard K8s (Kubeadm)**: Node RAM >= 4 GB (control plane >= 8 GB), CPU >= 4 cores, multi-master production clustering, need for full CNCF stack or advanced CNI (Cilium/Calico).
   - Generates an interactive recommendation report with an explicit override mechanism for the user.
4. **Access Automation & Passwordless Sudo**:
   - Generates and distributes dedicated SSH Ed25519 keypairs for cluster administration.
   - Configures `/etc/sudoers.d/99-k8s-admin` on all nodes to grant passwordless sudo execution (`NOPASSWD:ALL`) with syntax verification via `visudo -c`.
5. **OS Hardening & Container Runtime Setup**:
   - Disables swap permanently (`swapoff -a`, fstab modification).
   - Loads kernel modules: `overlay`, `br_netfilter`, `iscsi_tcp` (for Longhorn), `dm_crypt`.
   - Applies sysctl networking rules (`net.bridge.bridge-nf-call-iptables = 1`, `net.ipv4.ip_forward = 1`).
   - Installs and configures `containerd` with systemd cgroup driver (`SystemdCgroup = true`).
   - Validates firewall policies (UFW/iptables) for control-plane and worker ports.

---

#### Module B: Core Infrastructure Services (b.1, b.2, b.3)
1. **Distributed Storage (Longhorn)**:
   - Validates node prerequisites: `open-iscsi` running, `nfs-common` installed, mount propagation enabled.
   - Deploys Longhorn via declarative manifests/Helm with replica management (1 replica for single-node dev, 3 replicas for multi-node resilient storage).
   - Establishes `longhorn` as the default `StorageClass`.
2. **Local Registry & Garbage Collection (Harbor / Registry v2)**:
   - Deploys private container registry backed by Longhorn persistent volumes.
   - Configures node-level containerd trust (`/etc/containerd/certs.d/` or insecure registry config).
   - Implements automated image lifecycle management:
     - Deletion of untagged/dangling image manifests.
     - Tag retention policy (e.g., retain latest $N$ builds).
     - Automated or scheduled registry garbage collection (`registry garbage-collect`).
3. **Dual-Zone NGINX Ingress & Security Gateway**:
   - Deploys `ingress-nginx` with support for split routing:
     - **Zone 1: Private Management Network**:
       - Exposes Longhorn UI, Harbor UI, Kubernetes Dashboard, Prometheus/Grafana.
       - Enforces dual-layer security: Client mTLS certificates (`auth-tls-verify-client`) and CIDR IP whitelisting (`whitelist-source-range`).
     - **Zone 2: Public Web Network**:
       - Exposes public application endpoints based on virtual host FQDNs.
       - Integrates `cert-manager` for automated Let's Encrypt / external TLS certificates.

---

#### Module C: Developer & Operator Helper Tooling (b.4, b.5)
1. **Advanced Pod Operations CLI (`k8s-ctl pod ...`)**:
   - Capabilities: `logs`, `exec` / `sh`, `describe`, `restart`, `top`.
   - **Regex Matching Engine**: Accepts regular expressions for pod names across namespaces (or `-n <namespace>`).
   - **Decision Matrix**:
     - *0 matches*: Exits immediately with an informative error and available suggestions.
     - *1 match*: Executes immediately against the matched pod without unnecessary prompts.
     - *Multiple matches without `-a`*: Renders an interactive, numbered terminal selection table (showing pod name, ready state, restarts, node, age).
     - *Multiple matches with `-a` / `--all`*: Executes command concurrently or multiplexes log streams across all matching pods.
2. **Worker Node OS-Level Command Execution (`k8s-ctl node exec ...`)**:
   - Executes arbitrary OS commands directly on worker/control-plane nodes over SSH.
   - Supports node name regex, `--workers`, or `--all` flags with parallel output tagging.
3. **Container Image Builder & SemVer Manager (`k8s-ctl build`)**:
   - Discovers Dockerfile/Containerfile in target directory.
   - Provides semantic version bumping (`--bump patch|minor|major`) or git-commit / timestamp hashing.
   - Builds container image, tags with local registry FQDN, pushes to registry, and verifies digest.

---

#### Module D: Declarative Deployment Engine (c.1)
1. **Source Discovery & Git Synchronization**:
   - Supports local project directory or remote Git URL (cloned/cached locally under `./.cache/repos/`).
2. **Automated Build & Kustomize Integration**:
   - Inspects project to detect if image building is required before deployment.
   - Automatically executes image build, updates target image tag via `kustomize edit set image`, and synthesizes Kubernetes manifests.
3. **Execution & Rollout Verification**:
   - Pre-flight client dry-run verification (`kubectl apply --dry-run=client -k ...`).
   - Applies resources and monitors rollout status (`kubectl rollout status`).
   - Automatically provides roll-back on failed health checks.

---

### 4. Implementation Phasing Strategy

| Phase | Milestone | Deliverables | Verification Criteria |
| :--- | :--- | :--- | :--- |
| **Phase 0** | Architecture & Specification | Documents in `./.agents/artifacts/` & `./.agents/skills/` | User approval of technical architecture |
| **Phase 1** | Node Setup & Discovery | `./config/nodes.env`, hardware probes, SSH/sudoers, OS tuning | Successful non-interactive SSH & sudo on all nodes |
| **Phase 2** | Cluster Bootstrapping | K8s/K3s deployment scripts & kubeconfig generation | `kubectl get nodes` shows Ready status |
| **Phase 3** | Core Storage & Ingress | Longhorn, Harbor/Registry, NGINX dual-zone, Cert-manager | Dynamic PVC bound; private UI protected via mTLS/IP |
| **Phase 4** | Helper CLI & Node Exec | Regex pod helper (`exec`, `logs`, `-a`), node OS runner | Regex matches, single-run auto-exec, selection menu |
| **Phase 5** | Build & Deployment Engine | Image builder, SemVer bumper, Kustomize deployment pipeline | Git repo built, pushed to local registry & deployed |

---

### 5. Architectural Alignment & Decisions

1. **Host OS Baseline**:
   - Primary Focus: **Ubuntu / Debian-based distributions**.
   - Automated provisioning utilizes `apt-get` non-interactive package installations and Debian systemd management.
2. **Hardware Sizing Baseline**:
   - Minimum baseline: **>= 8 GB RAM** and **>= 4 CPU cores** per node.
   - Sizing scorecard warns if nodes fall below this baseline and strongly recommends K3s for lower overhead.
3. **Cluster Topology & Elastic Node Scaling**:
   - Flexible topology supporting **1 node (all-in-one)** to **$N$ nodes** (1 control-plane + $M$ workers).
   - Dynamic scaling utilities:
     - **Expansion**: `k8s-ctl node add <ip:host:role>` provisions prerequisites and joins node.
     - **Shrinkage**: `k8s-ctl node remove <node>` safely cordons, drains workloads, uninstalls agents, and removes node from cluster.
4. **Registry Architecture**:
   - **Default**: **Lightweight Docker Registry v2 + Web UI** with custom lifecycle management and in-pod garbage collection (~150MB RAM).
   - **Optional**: **Harbor** selectable for enterprise project RBAC and Trivy vulnerability scanning.
5. **High Availability Roadmap (TODO)**:
   - Current release: **Single Control Plane** with elastic worker scaling.
   - Roadmap (TODO): Multi-master HA with automated virtual IP failover via `kube-vip` or `keepalived`.
