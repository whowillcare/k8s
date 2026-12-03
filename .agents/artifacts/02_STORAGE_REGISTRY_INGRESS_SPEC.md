# Subsystem Specification: Storage, Local Registry, & Dual-Zone Ingress
## Modules: b.1 (Longhorn StorageClass), b.2 (Local Registry & Pruning), b.3 (NGINX Dual-Zone Routing)

> **Document Status**: Draft Proposal / For Review & Discussion  
> **Document Location**: `./.agents/artifacts/02_STORAGE_REGISTRY_INGRESS_SPEC.md`  
> **Target Manifests**: `./manifests/base/longhorn/`, `./manifests/base/registry/`, `./manifests/base/ingress-nginx/`  
> **Target Overlays**: `./manifests/overlays/private-mgmt/`, `./manifests/overlays/public-web/`  

---

### 1. Module b.1: Distributed Storage Engine (Longhorn)

#### 1.1 Architecture & Design
Longhorn provides enterprise-grade, highly available, distributed block storage directly attached to Kubernetes pods via dynamic VolumeClaimTemplates.

- **Primary StorageClass**: `longhorn` (flagged as `storageclass.kubernetes.io/is-default-class: "true"`).
- **Secondary High-Performance / Single-Node StorageClass**: `longhorn-single` (`numberOfReplicas: 1` for local caching/temporary dev workloads).
- **Default Data Directory**: `/var/lib/longhorn` (configurable in `./config/cluster.config.yaml` to allow dedicated NVMe/SATA SSD partitions).

#### 1.2 Pre-Flight Verification Check
Before deploying Longhorn, the setup automation runs the official pre-flight check script or verifies:
1. `iscsid` is active and running (`systemctl is-active iscsid`).
2. `nfs-common` / `nfs-utils` is installed.
3. Linux kernel contains `iscsi_tcp` module.
4. Mount propagation is enabled in the container runtime (`rshared`).
5. Free space on the data mount is at least 30 GB per node.

#### 1.3 StorageClass Definition (`./manifests/base/longhorn/storageclass.yaml`)
```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: longhorn
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: driver.longhorn.io
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  numberOfReplicas: "3" # Automatically reduced to "1" if single-node cluster
  staleReplicaTimeout: "2880"
  fromBackup: ""
  fsType: "ext4"
  dataLocality: "best-effort"
```

#### 1.4 Backup & Disaster Recovery
- Configurable S3 or NFS backup target via `./config/cluster.config.yaml`.
- Automated recurring snapshot / backup jobs managed directly via Longhorn CRDs (`RecurringJob`).

---

### 2. Module b.2: Local Container Registry & Lifecycle Pruning

#### 2.1 Registry Topology Options
The platform supports two deployment tiers depending on hardware capacity:

```
+-----------------------------------------------------------------------------------------+
| Feature / Characteristic | Harbor Registry Deployment     | Lightweight Registry v2    |
+--------------------------+--------------------------------+----------------------------+
| Target Architecture      | Multi-node / Enterprise (>8GB) | Low-footprint / K3s (<4GB) |
| Memory Footprint         | ~2.5 GB RAM                    | ~150 MB RAM                |
| Components               | Core, Registry, Web UI, Notary,| Docker Registry v2 +       |
|                          | Trivy Scanner, ChartMuseum     | Docker Registry Web UI     |
| Vulnerability Scanning   | Built-in CVE scanner (Trivy)   | Optional external scanner  |
| RBAC & Projects          | Granular project / user RBAC   | Basic HTTP authentication  |
| Storage Backend          | Longhorn ReadWriteMany (NFS)   | Longhorn ReadWriteOnce     |
+--------------------------+--------------------------------+----------------------------+
```

Both options share the same cluster-internal and external domain name (e.g., `registry.local.cluster` or user-defined domain in `./config/cluster.config.yaml`).

#### 2.2 Node-Level Trust & Containerd Integration
All nodes in the cluster must pull from the local registry without SSL rejection:
1. If using internal CA certificates:
   - Copy root CA to `/usr/local/share/ca-certificates/registry-ca.crt` and execute `update-ca-certificates`.
   - Configure containerd certs directory: `/etc/containerd/certs.d/registry.local.cluster/ca.crt`.
2. If using plain HTTP / local insecure mode (optional fallback):
   - Configure containerd `[plugins."io.containerd.grpc.v1.cri".registry.mirrors."registry.local.cluster"]` with `insecure_skip_verify = true`.

#### 2.3 Registry Lifecycle Management & Pruning Tool (`./scripts/helper/registry-prune.sh`)
Container registries grow rapidly if untagged layers and old build artifacts are not regularly purged.
The pruning system provides:
1. **Manifest Inspection & Catalog Query**:
   - Queries the Docker Registry v2 HTTP API (`/v2/_catalog` and `/v2/<name>/tags/list`).
2. **Tag Retention Policies**:
   - `--keep-last <N>`: Keeps the $N$ most recent version tags per repository and marks older tags for deletion.
   - `--delete-untagged`: Identifies manifests where tags have been superseded or detached.
   - `--delete-tag <repo>:<tag>`: Forcefully deletes a specific tag reference.
3. **Automated Garbage Collection**:
   - Deleting a manifest only marks blobs as unreferenced. The pruning tool executes a garbage collection run on the registry container:
     ```bash
     # Invoked via Kubernetes exec on the registry pod
     kubectl -n registry exec -i deployment/registry -- \
       registry garbage-collect /etc/docker/registry/config.yml -m
     ```
   - Scheduled as an optional weekly Kubernetes `CronJob` to prevent disk bloat.

---

### 3. Module b.3: NGINX Ingress Controller & Dual-Zone Routing

#### 3.1 Architecture Overview
The platform deploys `ingress-nginx` as the unified HTTP/HTTPS edge gateway, segregated into two logical zones using annotations and ingress classes:

```
[ Incoming Requests ]
         |
         v
+-----------------------------------------------------------------------------------------+
|                                NGINX Ingress Controller                                 |
+-----------------------------------------------------------------------------------------+
         |                                                                |
         | (Host: *.mgmt.internal / Private IP)                           | (Host: *.domain.com)
         v                                                                v
+---------------------------------------+        +----------------------------------------+
|      ZONE 1: Management Zone          |        |          ZONE 2: Public Zone           |
+---------------------------------------+        +----------------------------------------+
| Services:                             |        | Services:                              |
| - Longhorn UI (longhorn.mgmt.internal)|        | - Public Web Applications              |
| - Harbor UI (registry.mgmt.internal)  |        | - Customer APIs                        |
| - Kubernetes Dashboard                |        | - Webhooks                             |
|                                       |        |                                        |
| Security Enforcement:                 |        | Security Enforcement:                  |
| 1. Client mTLS (Client Certificate)   |        | 1. Let's Encrypt TLS (cert-manager)    |
| 2. IP CIDR Whitelist (e.g. 192.168.0/24)|      | 2. Rate Limiting                       |
| 3. Optional Basic Auth fallback       |        | 3. Standard HTTPS Redirection          |
+---------------------------------------+        +----------------------------------------+
```

#### 3.2 Zone 1: Private Management Routing Specification
Private management services (Longhorn UI, Harbor, Prometheus) are strictly prevented from public exposure.

**Ingress Manifest Template (`./manifests/overlays/private-mgmt/longhorn-ingress.yaml`)**:
```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: longhorn-ui-private
  namespace: longhorn-system
  annotations:
    kubernetes.io/ingress.class: "nginx"
    # --- 1. IP Whitelisting ---
    nginx.ingress.kubernetes.io/whitelist-source-range: "192.168.1.0/24,10.0.0.0/8"
    # --- 2. Mutual TLS (mTLS) Authentication ---
    nginx.ingress.kubernetes.io/auth-tls-secret: "ingress-nginx/management-ca-secret"
    nginx.ingress.kubernetes.io/auth-tls-verify-client: "on"
    nginx.ingress.kubernetes.io/auth-tls-verify-depth: "1"
    # --- 3. SSL Configuration ---
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
spec:
  tls:
  - hosts:
    - longhorn.mgmt.local
    secretName: longhorn-mgmt-tls
  rules:
  - host: longhorn.mgmt.local
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: longhorn-frontend
            port:
              number: 80
```

**Client Certificate Generation Script**:
- The platform includes a helper script (`./scripts/helper/gen-client-cert.sh`) that signs client certificates against the cluster's internal management CA.
- Operators import this `.p12` / `.crt` certificate into their browser or curl commands (`curl --cert client.crt --key client.key https://longhorn.mgmt.local`) to access the management UI.

#### 3.3 Zone 2: Public Web Routing Specification
Public endpoints are accessible globally via standard domain names and secured with automated TLS certificates:

**Cert-Manager Integration**:
- ClusterIssuer configured for Let's Encrypt (Production & Staging HTTP01 or DNS01 challenges).
- Automatic certificate renewal 30 days prior to expiry.

**Public Ingress Template (`./manifests/overlays/public-web/app-ingress.yaml`)**:
```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: public-app-ingress
  namespace: default
  annotations:
    kubernetes.io/ingress.class: "nginx"
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
    nginx.ingress.kubernetes.io/limit-rps: "20"
spec:
  tls:
  - hosts:
    - app.example.com
    secretName: app-example-tls
  rules:
  - host: app.example.com
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: app-service
            port:
              number: 80
```

---

### 4. Verification & Health Check Plan

1. **Storage Validation**:
   - Deploy test PVC referencing `storageClassName: longhorn`.
   - Verify PVC binds automatically and data survives pod deletion.
2. **Registry & Pruning Validation**:
   - Push multi-tag images.
   - Run `./scripts/helper/registry-prune.sh --keep-last 2`.
   - Confirm garbage-collection purges dangling blobs.
3. **Ingress Validation**:
   - Request private management endpoint from untrusted external IP -> Verify `403 Forbidden`.
   - Request private management endpoint without client certificate -> Verify `400 Bad Request (No required SSL certificate was sent)`.
   - Request private management endpoint with client certificate from whitelisted IP -> Verify `200 OK`.
   - Request public domain -> Verify valid Let's Encrypt certificate and `200 OK`.
