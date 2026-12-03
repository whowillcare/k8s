# Subsystem Specification: Cluster Setup & Node Preparation
## Modules: a.1 (Discovery & Sizing), a.2 (Access & Security), a.3 (Prerequisites & Runtime)

> **Document Status**: Draft Proposal / For Review & Discussion  
> **Document Location**: `./.agents/artifacts/01_SETUP_PIPELINE_SPEC.md`  
> **Target Scripts**: `./scripts/setup/`  
> **Target Configs**: `./config/nodes.env`, `./config/cluster.config.yaml`  

---

### 1. Module a.1: Setup Preparation & Node Discovery

#### 1.1 Configuration Schema (`./config/nodes.env`)
The system expects node topology and access credentials defined in an environment configuration file. If this file does not exist, an interactive CLI wizard prompts the user and generates it.

```bash
# --- Cluster Node Topology ---
# Format: IP:HOSTNAME:ROLE (role can be: control-plane, worker, or all-in-one)
CLUSTER_NODES=(
  "192.168.1.101:k8s-cp-01:control-plane"
  "192.168.1.102:k8s-worker-01:worker"
  "192.168.1.103:k8s-worker-02:worker"
)

# --- Remote Access Credentials ---
SSH_USER="kubeadmin"
SSH_PORT="22"
SSH_KEY_PATH="${HOME}/.ssh/id_ed25519"
SSH_PASS="" # Optional: only used during initial key bootstrap if key is not yet installed

# --- Cluster Engine Preference ---
# Options: "auto" (engine recommends based on hardware), "k8s" (kubeadm), "k3s" (lightweight)
CLUSTER_ENGINE_PREFERENCE="auto"

# --- Network Subnets ---
POD_CIDR="10.244.0.0/16"
SERVICE_CIDR="10.96.0.0/12"
CLUSTER_DNS_IP="10.96.0.10"
```

#### 1.2 Interactive Fallback Flowchart
If `./config/nodes.env` is missing or missing target nodes:
1. Prompt for Control-Plane Node IP/hostname.
2. Prompt for Worker Node IPs/hostnames (comma-separated or sequential prompt).
3. Prompt for SSH username, SSH port, and initial password or SSH key path.
4. Test basic SSH connectivity to each node.
5. Save inputs to `./config/nodes.env`.

#### 1.3 Hardware & Resource Telemetry Probing
The discovery agent executes non-destructive diagnostic commands on all candidate nodes:

```bash
# Probing Commands Executed Over SSH:
CPU_CORES=$(nproc)
CPU_ARCH=$(uname -m)
TOTAL_RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
AVAIL_RAM_MB=$(free -m | awk '/^Mem:/{print $7}')
DISK_ROOT_AVAIL_GB=$(df -BG / | awk 'NR==2 {gsub("G",""); print $4}')
OS_DISTRO=$(grep '^ID=' /etc/os-release | cut -d= -f2 | tr -d '"')
OS_VERSION=$(grep '^VERSION_ID=' /etc/os-release | cut -d= -f2 | tr -d '"')
KERNEL_VERSION=$(uname -r)
HAS_SWAP=$(swapon --show | wc -l)
```

#### 1.4 Sizing & Recommendation Engine (K8s vs K3s)
The recommendation engine analyzes node metrics against minimum and recommended thresholds:

```
+------------------------------------------------------------------------------------------+
| Telemetry Metric       | K3s Threshold               | Standard K8s (Kubeadm) Threshold   |
+------------------------+-----------------------------+------------------------------------+
| Control Plane RAM      | Minimum: 1 GB               | Minimum: 4 GB                      |
|                        | Recommended: 2-4 GB         | Recommended: 8 GB+                 |
| Worker RAM             | Minimum: 512 MB             | Minimum: 2 GB                      |
|                        | Recommended: 2-4 GB         | Recommended: 4-8 GB+               |
| CPU Cores              | Minimum: 1 core             | Minimum: 2 cores                   |
|                        | Recommended: 2 cores        | Recommended: 4 cores+              |
| Control Plane Footprint| ~500 MB RAM active          | ~2.5 GB RAM active                 |
| Datastore              | SQLite/Kine (single) / etcd | Dedicated etcd cluster (Raft)      |
| Storage Pre-req (Disk) | >= 20 GB free               | >= 50 GB free (for Longhorn disks) |
+------------------------+-----------------------------+------------------------------------+
```

**Recommendation Logic**:
- If any Control Plane node has `< 4 GB RAM` OR `< 2 CPU cores`:
  -> **STRONG RECOMMENDATION**: **K3s**.
- If all nodes have `>= 8 GB RAM`, `>= 4 CPU cores`, and multi-node setup:
  -> **RECOMMENDATION**: **Standard K8s (Kubeadm)** for native CNCF compliance, multi-master scalability, and advanced CNI capabilities.
- The user is presented with a summary scorecard and can confirm the recommendation or manually choose between `k8s` and `k3s`.

---

### 2. Module a.2: User Access & Passwordless Sudo Setup

#### 2.1 SSH Key Infrastructure & Git-Ignored Key Storage
1. Dedicated cluster admin key location: `./config/certs/k8s_admin_ed25519`.
2. Protected by `.gitignore` rules (`config/certs/`, `*_ed25519*`, `*.key`) so it is never committed to Git.
3. Automatically generated if not present: `ssh-keygen -t ed25519 -N "" -f ./config/certs/k8s_admin_ed25519 -C "k8s-cluster-admin"`.

#### 2.2 Bootstrap User (`SSH_INIT_USER`) & In-Memory Password Purge
Bare-metal nodes or fresh cloud images often only have an initial user (e.g. `root` or `ubuntu`):
1. **Interactive Password Read**: The temporary bootstrap password for `SSH_INIT_USER` is read interactively into memory via `read -s`. It is NEVER stored in `./config/nodes.env` or on disk.
2. **Permanent Admin Provisioning**: Connecting as `SSH_INIT_USER`, the script creates `SSH_USER` (if missing), adds it to the sudo group, sets up passwordless sudoers (`/etc/sudoers.d/99-k8s-admin`), and installs the cluster administrative public key into `/home/${SSH_USER}/.ssh/authorized_keys`.
3. **Passwordless Sudo Automation**:
   `/etc/sudoers.d/99-k8s-admin`:
   ```sudoers
   # Kubernetes cluster automation - passwordless sudoers rule
   kubeadmin ALL=(ALL) NOPASSWD:ALL
   ```
   Validated with `visudo -c -f /etc/sudoers.d/99-k8s-admin`.
4. **Security Purge**: Once passwordless key access and `sudo -n true` are verified for `SSH_USER` across all nodes, the temporary password variable is explicitly cleared from memory (`unset temp_password`), and any password lines in `./config/nodes.env` are removed. All ongoing cluster management uses key-based passwordless access.

---

### 3. Module a.3: Operating System, Kernel, & Container Runtime Prerequisites

#### 3.1 Swap Management
Kubernetes memory scheduling requires swap to be disabled:
1. Immediate runtime deactivation: `swapoff -a`.
2. Permanent fstab modification: Comments out any active swap partitions or swapfiles in `/etc/fstab` using:
   `sed -ri '/\sswap\s/s/^#?/#/' /etc/fstab`.
3. Systemd swap unit masking: `systemctl mask $(systemctl list-unit-files | grep -i swap | awk '{print $1}')` if applicable.

#### 3.2 Kernel Modules & Sysctl Network Parameters
1. Kernel modules file: `/etc/modules-load.d/k8s-cri.conf`
   ```conf
   overlay
   br_netfilter
   iscsi_tcp
   dm_crypt
   ```
2. Dynamic module loading: `modprobe overlay && modprobe br_netfilter && modprobe iscsi_tcp`.
3. Sysctl configuration file: `/etc/sysctl.d/99-kubernetes-cri.conf`
   ```conf
   net.bridge.bridge-nf-call-iptables  = 1
   net.bridge.bridge-nf-call-ip6tables = 1
   net.ipv4.ip_forward                 = 1
   fs.inotify.max_user_watches         = 524288
   fs.inotify.max_user_instances       = 8192
   ```
4. Apply parameters immediately: `sysctl --system`.

#### 3.3 Container Runtime Engine (`containerd`)
1. Installs latest stable `containerd.io`.
2. Generates default configuration and enables systemd cgroup driver:
   ```bash
   mkdir -p /etc/containerd
   containerd config default | sed 's/SystemdCgroup = false/SystemdCgroup = true/' > /etc/containerd/config.toml
   ```
3. Configures local registry insecure/certificate trust directory:
   `/etc/containerd/certs.d/` pointing to the cluster's internal registry domain.
4. Starts and enables service: `systemctl enable --now containerd`.

#### 3.4 Storage & Utility Packages (Pre-requisites for Longhorn & Networking)
Installs necessary packages across all nodes:
- Storage: `open-iscsi` (with `systemctl enable --now iscsid`), `nfs-common` (or `nfs-utils` on RHEL), `util-linux`, `cryptsetup`.
- Utilities: `curl`, `wget`, `jq`, `socat`, `conntrack`, `ipset`, `iptables`.

#### 3.5 Firewall Port Map
Ensures firewall rules (UFW or Firewalld) do not block cluster traffic:
- **Control Plane Inbound**: `6443/tcp` (API), `2379-2380/tcp` (etcd), `10250/tcp` (kubelet), `10259/tcp` (scheduler), `10257/tcp` (controller-manager).
- **Worker Node Inbound**: `10250/tcp` (kubelet), `30000-32767/tcp` (NodePort Services).
- **CNI / Overlay Network**: `8472/udp` (Flannel VXLAN) or `4789/udp` (Calico/Cilium VXLAN), `179/tcp` (BGP if used).
- **Longhorn Storage Data Engine**: `9500-9504/tcp` (Longhorn engine and instance managers).

---

### 4. Step-by-Step Execution Lifecycle

```
[Start Setup]
      |
      v
Check ./config/nodes.env exists?
   ├── No  --> Launch Interactive CLI Wizard -> Write ./config/nodes.env
   └── Yes --> Parse Target Nodes
      |
      v
Deploy / Test SSH Keypair & Passwordless Sudoers
      |
      v
Run Hardware & OS Diagnostics across all nodes
      |
      v
Calculate K8s vs K3s Sizing Scorecard
      |
      v
Present Recommendation -> User Confirms Engine Choice
      |
      v
Configure Kernel Modules, Sysctl, Swap Off, containerd, and iSCSI
      |
      v
Bootstrap Master / Join Workers (Kubeadm or K3s binary)
      |
      v
Export Kubeconfig to `./config/kubeconfig.yaml`
```

---

### 5. Elastic Node Scaling (Cluster Expansion & Shrinkage)

The platform supports expanding or shrinking worker and control-plane nodes on-demand.

#### 5.1 Node Expansion (`k8s-ctl node add <ip:hostname:role>`)
1. **Access Bootstrap**: Automatically deploys the administrator's Ed25519 public SSH key and establishes `/etc/sudoers.d/99-k8s-admin` for passwordless sudo.
2. **OS Tuning**: Configures swap deactivation, kernel modules, sysctl network settings, `containerd`, and `open-iscsi`.
3. **Cluster Join**: Queries primary control plane for join tokens, joins the node as a worker agent (or additional server), and verifies `Ready` status in `kubectl get nodes`.
4. **Inventory Sync**: Updates `./config/nodes.env` to track the expanded cluster topology.

#### 5.2 Node Shrinkage (`k8s-ctl node remove <node>`)
1. **Cordon**: Executes `kubectl cordon <node>` to mark the node as unschedulable.
2. **Drain**: Safely evicts running workloads via `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --force`.
3. **Agent Teardown**: Remotely executes the agent uninstallation script (`k3s-agent-uninstall.sh` or `kubeadm reset -f`).
4. **Cluster Object Deletion**: Removes the node object from the Kubernetes API via `kubectl delete node <node>`.
5. **Inventory Sync**: Deletes the node entry from `./config/nodes.env`.
