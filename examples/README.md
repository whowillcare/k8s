# Dual Web Instances & Automated Deployment / Undeployment Guide

This directory provides two distinct example patterns for deploying and managing containerized services on the Kubernetes platform:

1. **Instance 1: As-Is Upstream Service** ([`./examples/instance1-as-is/`](./instance1-as-is/))
   - Uses an existing upstream base image (`node:20-alpine`) directly as-is without requiring a local container build.
   - Deployed in the **Protected Management Zone (Zone 1)** with IP Whitelist ACL (`192.168.0.0/16,10.0.0.0/8`) and Mutual TLS (mTLS) enforcement.
   - Mapped Domain: `as-is.mgmt.local`

2. **Instance 2: Locally Built Service with Shared Storage & Config** ([`./examples/instance2-local-build/`](./instance2-local-build/))
   - Multi-replica web service demonstrating **generic image naming** overridden cleanly in `kustomization.yaml`.
   - **Shared Configuration**: Mounted ConfigMap (`/app/config/app-settings.json`) providing shared operational parameters across all replicas.
   - **Concurrent Shared Storage**: Mounted Longhorn **ReadWriteMany (RWX)** PersistentVolumeClaim (`/app/shared-data`) allowing concurrent read/write access across replicas scheduled on different worker nodes.
   - Built locally, SemVer-bumped, pushed to the cluster's private registry (`${REGISTRY_HOST}:${REGISTRY_PORT}` from `./config/nodes.env`), patched in Kustomize, and rolled out.
   - Mapped Domain: `local-build.mgmt.local`

3. **Database Example: Production PostgreSQL with Longhorn Storage** ([`./examples/database-postgresql/`](./database-postgresql/))
   - Relational database engine (`postgres:16-alpine`) backed by dedicated Longhorn **ReadWriteOnce (RWO)** persistent block storage (5Gi).
   - Automated schema creation and seed data execution via mounted ConfigMap (`/docker-entrypoint-initdb.d/01-init-schema.sql`).
   - Secure credential management via Kubernetes Secret (`postgres-secret`).
   - Automated health probes (`pg_isready`), `recreate` rollout strategy, and bundled verification test suite (`./test_connection.sh`).

4. **Instance 3: On-Demand Build + Helm Install + Cloudflare Tunnel & DNS** ([`./examples/instance3-helm-cloudflare-tunnel/`](./instance3-helm-cloudflare-tunnel/))
   - Checks the local registry first and builds/pushes `tunnel-demo:v0.1.0` only on demand (or when `--build` is passed).
   - Deploys a local Helm chart (`./chart`) into namespace `tunnel-demo` with an internal-only `ClusterIP` Service (no public `NodePort` or `Ingress`).
   - Reads `CF_API_TOKEN` and `CF_DOMAIN` from `./config/dns.env`, initializes `cloudflared` in Kubernetes, routes `tunnel-demo.${CF_DOMAIN}` to the internal Service, and creates a proxied Cloudflare DNS `CNAME` record automatically.

---

## 1. Automated Deployment Pipeline (`k8s-ctl deploy`)

The platform deployer automatically inspects the target directory or Git repository:
- **Auto-Build Detection**: If a `package.yaml` packaging manifest or `Dockerfile`/`Containerfile` is present in the source directory, `k8s-ctl deploy` automatically resolves the build location, builds the container image(s) (leveraging `VERSION` or auto-generating tags), pushes them to the cluster registry (`${REGISTRY_HOST}:${REGISTRY_PORT}`), and updates the Kustomize manifests before deploying.
- **As-Is Passthrough**: If no `package.yaml` or container build file is present, it deploys the existing manifests as-is.

### A. Deploy Instance 1 (As-Is Upstream Image):
```bash
# Deploys directly using node:20-alpine without building
k8s-ctl deploy ./examples/instance1-as-is
```

### B. Deploy Instance 2 (Automated Local Build & Push):
```bash
# Automatically detects Dockerfile, bumps version, builds, pushes to ${REGISTRY_HOST}:${REGISTRY_PORT}, and deploys
k8s-ctl deploy ./examples/instance2-local-build
```

### C. Deploy Database (PostgreSQL with Longhorn Block Storage):
```bash
# Deploys PostgreSQL with Longhorn RWO volume, Secret, ConfigMap init scripts, and ClusterIP service
k8s-ctl deploy ./examples/database-postgresql

# Verify database connection and storage persistence:
./examples/database-postgresql/test_connection.sh
```

### D. Deploy Instance 3 (On-Demand Build + Helm + Cloudflare Tunnel & DNS):
```bash
# Builds on demand if missing in registry, installs Helm chart, deploys cloudflared, and binds DNS
k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel

# Override the exposed hostname from the CLI:
k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel --hostname demo.example.com

# Cleanly remove tunnel route, DNS CNAME, and Helm release:
k8s-ctl undeploy ./examples/instance3-helm-cloudflare-tunnel
```

### E. Build, Deploy & Tunnel Flags:
- `--build`: Force an image rebuild even if the tag already exists in the local registry.
- `--skip-build`: Bypass the build phase and deploy using the currently tagged image.
- `-o, --overlay <name>`: Select a specific Kustomize overlay or Helm `values-<name>.yaml`.
- `-n, --namespace <ns>`: Override target namespace.
- `--tunnel` / `--no-tunnel`: Force or skip Cloudflare Tunnel & DNS automation.
- `--hostname <fqdn>`: Override the first tunnel hostname defined in `package.yaml`.
- `--env-file <path>`: Load Cloudflare/ACME variables from a custom env file (default: `./config/dns.env`).

---

## 2. Declarative Undeployment Pipeline (`k8s-ctl undeploy`)

To remove or undo workloads deployed from a local folder or remote Git repository, use `k8s-ctl undeploy`. It locates the target Kustomize manifests and cleanly deletes all associated resources (Deployments, Services, Ingresses, ConfigMaps):

```bash
# Undeploy Instance 1:
k8s-ctl undeploy ./examples/instance1-as-is

# Undeploy Instance 2:
k8s-ctl undeploy ./examples/instance2-local-build

# Undeploy from remote Git repository:
k8s-ctl undeploy https://github.com/myorg/web-service.git --branch main -o staging
```

---

## 3. How to Specify Mapped Domains & SSL Keys

### A. Mapped Domain
In the Ingress manifest, specify the domain under `spec.rules[].host`:
```yaml
spec:
  ingressClassName: "nginx"
  rules:
  - host: "as-is.mgmt.local"
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: instance1-as-is
            port:
              number: 80
```
> Add domain resolution to `/etc/hosts` or local DNS:
> ```bash
> <INGRESS_EXTERNAL_IP> as-is.mgmt.local local-build.mgmt.local
> ```

---

### B. SSL Server Certificate & Private Key
Configured under `spec.tls[]`:
```yaml
spec:
  tls:
  - hosts:
    - as-is.mgmt.local
    secretName: instance1-as-is-tls
```

To create or regenerate the TLS Secret:
```bash
# Run the helper script included in each example directory:
./examples/instance1-as-is/certs/generate_tls_secret.sh
./examples/instance2-local-build/certs/generate_tls_secret.sh
```

---

## 4. Reverse Proxy Setup, F5 NGINX Annotations & Cloudflare Tunnel

For **F5 NGINX Ingress Controller** (`nginx.org/*` + `Policy` CRDs), or zero-port external exposure via **Cloudflare Tunnel** (`k8s-ctl tunnel`):

| Feature | F5 NGINX (`nginx.org`) / Tunnel | Example | Purpose |
| :--- | :--- | :--- | :--- |
| **HTTPS Redirection** | `nginx.org/redirect-to-https` | `"true"` | Forces HTTP to HTTPS |
| **IP Whitelist (ACL)** | `Policy` (`spec.accessControl`) + `nginx.org/policies` | `"my-ingress-acl"` | Restricts access to specific CIDRs (managed via `k8s-ctl ingress acl`) |
| **Client mTLS Auth** | `Policy` (`spec.ingressMTLS`) + `nginx.org/policies` | `"my-ingress-mtls"` | Requires signed client certificate (managed via `k8s-ctl ingress acl set-mtls`) |
| **Upload Size Limit** | `nginx.org/client-max-body-size` | `"20m"` | Max client upload body size |
| **Upstream Timeout** | `nginx.org/proxy-read-timeout` | `"600s"` | Max wait time for backend responses |
| **Public Tunnel + DNS** | `package.yaml` `tunnel.expose` / `k8s-ctl tunnel expose` | `http://svc.ns.svc.cluster.local:80` | Exposes internal ClusterIP service via `cloudflared` + proxied Cloudflare CNAME |

---

## 5. Live Access Control Management (`k8s-ctl ingress acl`)

Inspect or update security rules on any live Ingress:
```bash
# View all ingress security policies:
k8s-ctl ingress acl list

# Toggle mTLS:
k8s-ctl ingress acl set-mtls instance1-as-is-ingress off -n default

# Add or remove allowed IPs on live ingress:
k8s-ctl ingress acl add-ip instance1-as-is-ingress 192.168.1.50/32 -n default
k8s-ctl ingress acl remove-ip instance1-as-is-ingress 10.0.0.0/8 -n default
```
