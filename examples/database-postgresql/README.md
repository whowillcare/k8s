# Production-Ready PostgreSQL Database Example

This example demonstrates deploying a production-ready **PostgreSQL 16** relational database on Kubernetes backed by **Longhorn persistent block storage**, automated schema initialization via **ConfigMap**, and credential management via **Secret**.

---

## Architecture Overview

```
+-----------------------------------------------------------------------------------+
| Kubernetes Cluster (default namespace)                                            |
|                                                                                   |
|  +---------------------+                                                          |
|  | Secret              |                                                          |
|  | (postgres-secret)   |---+                                                      |
|  +---------------------+   |                                                      |
|                            v                                                      |
|  +---------------------+  +----------------------------------------------------+  |
|  | ConfigMap           |->| Deployment: postgresql (replicas: 1)               |  |
|  | (postgres-init-sql) |  |   image: postgres:16-alpine                        |  |
|  +---------------------+  |   env: POSTGRES_DB, POSTGRES_USER, POSTGRES_PASS   |  |
|                           |   probes: pg_isready liveness & readiness          |  |
|                           +----------------------------------------------------+  |
|                                     |                                 ^           |
|                                     v                                 |           |
|                   +------------------------------------+  +--------------------+  |
|                   | Longhorn PVC: postgres-pvc (5Gi)   |  | Service            |  |
|                   | accessMode: ReadWriteOnce (RWO)    |  | postgresql:5432    |  |
|                   | subPath: pgdata                    |  | (ClusterIP)        |  |
|                   +------------------------------------+  +--------------------+  |
+-----------------------------------------------------------------------------------+
```

### Key Engineering Practices
1. **Persistent Block Storage**: Backed by Longhorn with `ReadWriteOnce` (RWO), providing high IOPS block storage with automatic replication across the physical cluster nodes.
2. **`subPath: pgdata`**: Linux filesystems (ext4/xfs) place a `lost+found` directory at the root of a mounted volume. Mounting directly to `PGDATA=/var/lib/postgresql/data/pgdata` prevents `initdb` from failing on volume initialization.
3. **Deployment `strategy: Recreate`**: Prevents multi-attachment errors on RWO storage by ensuring the old pod terminates and releases the storage lock before a new pod is scheduled.
4. **Declarative Initialization**: Initial SQL scripts in `k8s/configmap-init.yaml` are mounted into `/docker-entrypoint-initdb.d/` and execute automatically during initial database creation.
5. **Zero-Hardcoded Images**: Image names can be freely overridden using Kustomize (`kustomization.yaml`).

---

## Directory Layout

```
examples/database-postgresql/
├── README.md               # Architecture, deployment, connection, and backup guide
├── test_connection.sh      # Automated health check, query, and write verification script
└── k8s/
    ├── kustomization.yaml   # Kustomize manifest bundle
    ├── secret.yaml          # Database credentials (DB, User, Password)
    ├── configmap-init.yaml  # Initial schema and seed data SQL
    ├── pvc.yaml             # 5Gi Longhorn PersistentVolumeClaim (RWO)
    ├── deployment.yaml      # PostgreSQL workload with health probes and volume mounts
    └── service.yaml         # Internal ClusterIP Service on port 5432
```

---

## 1. Deploying the Database

Deploy using the unified cluster management CLI `k8s-ctl`:

```bash
./bin/k8s-ctl deploy ./examples/database-postgresql
```

The CLI will:
1. Validate the manifests with a pre-flight dry run.
2. Apply the `k8s/kustomization.yaml` bundle.
3. Automatically wait and verify rollout health for the `postgresql` workload.

---

## 2. Verifying Health and Storage Persistence

Run the bundled verification script:

```bash
./examples/database-postgresql/test_connection.sh
```

This script automatically:
1. Locates the active PostgreSQL pod and identifies its assigned cluster node.
2. Verifies connectivity using `pg_isready`.
3. Reads the seeded tables created by the initialization ConfigMap (`cluster_nodes`).
4. Writes a new record to the `application_events` table on the Longhorn storage volume.
5. Queries the table back to confirm data was successfully persisted.

---

## 3. Connecting to the Database

### Internal Cluster Access (Microservices)
Any microservice running inside the Kubernetes cluster can connect to PostgreSQL using internal DNS:

```
Host    : postgresql.default.svc.cluster.local
Port    : 5432
Database: appdb
Username: appuser
Password: CHANGE_ME_BEFORE_DEPLOY   # Set in ./k8s/secret.yaml (or override via overlay before production use)
```

**Standard Connection String:**
```text
postgresql://appuser:CHANGE_ME_BEFORE_DEPLOY@postgresql.default.svc.cluster.local:5432/appdb
```

### Interactive CLI Session
To open an interactive `psql` console inside the running pod:

```bash
kubectl exec -it deployment/postgresql -c postgresql -- psql -U appuser -d appdb
```

### Local Workstation Access via Port-Forwarding
To connect using database GUI clients (e.g., DBeaver, pgAdmin, DataGrip) on your local machine:

```bash
kubectl port-forward svc/postgresql 5432:5432
```
Then connect to `localhost:5432` with username `appuser` and database `appdb`.

---

## 4. Backup and Disaster Recovery

### Creating a Database Backup (`pg_dump`)
```bash
kubectl exec deployment/postgresql -c postgresql -- \
  pg_dump -U appuser -d appdb --format=custom > backup_$(date +%Y%m%d_%H%M%S).dump
```

### Restoring from a Backup
```bash
cat backup_*.dump | kubectl exec -i deployment/postgresql -c postgresql -- \
  pg_restore -U appuser -d appdb --clean --if-exists
```

---

## 5. Teardown / Undeployment

To safely remove the PostgreSQL instance, run:

```bash
./bin/k8s-ctl undeploy ./examples/database-postgresql
```
