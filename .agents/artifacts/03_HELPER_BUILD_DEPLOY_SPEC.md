# Subsystem Specification: Helper Tools, Container Build, & Declarative Deployment
## Modules: b.4 (Helper Functions & Regex Pod Operations), b.5 (Build Engine), c.1 (Kustomize Deployment Pipeline)

> **Document Status**: Draft Proposal / For Review & Discussion  
> **Document Location**: `./.agents/artifacts/03_HELPER_BUILD_DEPLOY_SPEC.md`  
> **Target Scripts**: `./scripts/helper/k8s-pod.sh`, `./scripts/helper/node-exec.sh`, `./scripts/build/build-image.sh`, `./scripts/deploy/deploy-app.sh`  
> **Unified CLI Entrypoint**: `./bin/k8s-ctl`  

---

### 1. Module b.4: Helper Functions & Quick Shortcuts CLI

The helper utility (`./bin/k8s-ctl` or standalone helper script `./scripts/helper/k8s-pod.sh`) eliminates tedious `kubectl` pod name lookups and enables rapid operations via **Regular Expression matching**.

#### 1.1 Pod Operations Feature Set
- `k8s-ctl pod logs [regex] [options]` (Stream / tail logs)
- `k8s-ctl pod exec [regex] [options] -- [command]` (Shell / exec into pod)
- `k8s-ctl pod describe [regex] [options]` (Describe pod state / events)
- `k8s-ctl pod restart [regex] [options]` (Trigger rolling restart of owning controller)
- `k8s-ctl pod delete [regex] [options]` (Force or grace-delete pod)

#### 1.2 Regex Matching & Decision Logic
The core algorithmic flow guarantees speed when unambiguous, and interactive clarity when ambiguous:

```
[ User runs: k8s-ctl pod exec -n default "auth-api.*" -- sh ]
                           |
                           v
          Query pods in target namespace (-n)
          Match pod names against regex pattern
                           |
                           v
                 Count matching pods
                           |
          +----------------+----------------+
          |                                 |
       Count = 0                        Count = 1
          |                                 |
    [ ERROR OUT ]                   [ EXECUTE DIRECTLY ]
  "No pods matched pattern."       No prompt, no delay.
  Exit code: 1                     Invokes kubectl immediately.
                                            |
                                            v
                                        Count > 1
                                            |
                         +------------------+------------------+
                         |                                     |
                  Flag -a / --all passed?             Flag -a NOT passed
                         |                                     |
                  [ BATCH EXECUTE ]                   [ INTERACTIVE MENU ]
            Execute against ALL matched pods    Render numbered table of pods:
            (e.g., parallel logs or commands)   [1] auth-api-7b8f99-4d1x (Running)
                                                [2] auth-api-7b8f99-9m2k (Running)
                                                [3] auth-api-worker-5c6e (Running)
                                                Prompt user: "Select target [1-3]: "
                                                Execute against chosen pod.
```

#### 1.3 Command-Line Syntax & Flag Specification
- `-n, --namespace <ns-regex>`: Targets specific namespace or namespace regular expression pattern (default: `default`). Can also accept `-A` / `--all-namespaces` (equivalent to `-n '.*'`).
- `-c, --container <container>`: Specific container within multi-container pod.
- `-a, --all`: Executes the operation against ALL matching pods across all matching namespaces simultaneously.
- `-f, --follow`: Toggles log following.
- `--tail <lines>`: Number of lines to show (default: 100).
- `-w, --worker`: Only match pods running on worker nodes.

**CLI Execution Examples**:
```bash
# 1. Exact or regex match with 1 pod -> Instant execution
./bin/k8s-ctl pod exec "redis.*" -- redis-cli ping

# 2. Namespace regex matching multiple instances without -a -> Shows interactive numbered prompt
./bin/k8s-ctl pod logs -n "mariadb.*"
# Output:
# Multiple pods (2) matched pattern '.*' across namespace(s) 'mariadb.*':
#   [ 1] mariadb-api   mariadb-api-7888b45447-jnb5b   1/1   Running   27h
#   [ 2] mariadb       mariadb-5d9b585776-l94x2       1/1   Running   27h
# Select a pod [1-2, or 'q' to quit]: 1

# 3. Match multiple pods across multiple namespaces with -a -> Batch executes across all
./bin/k8s-ctl pod logs -n "spider.*" -a "parser.*" --tail 50
```

#### 1.4 Worker Node OS-Level Command Execution (`k8s-ctl node exec`)
Enables cluster administrators to run raw Linux operating system commands across the underlying nodes without manually hopping between SSH sessions:

**Syntax**:
`./bin/k8s-ctl node exec [node-regex] [options] -- <command>`

**Flags & Targeting**:
- `--workers`: Targets all registered worker nodes.
- `--control-plane`: Targets all control-plane / master nodes.
- `--all`: Targets every node in the cluster inventory.
- `-p, --parallel`: Runs SSH command concurrently across target nodes and prefixes output lines with `[hostname]`.

**CLI Execution Examples**:
```bash
# Check disk usage across all worker nodes
./bin/k8s-ctl node exec --workers -- "df -h /var/lib/longhorn"

# Restart containerd on a specific node matched by regex
./bin/k8s-ctl node exec "worker-0[12]" -- "sudo systemctl restart containerd"
```

---

### 2. Module b.5: Container Image Build & Versioning Engine

The build utility (`./scripts/build/build_image.sh` or `k8s-ctl build`) automates the building, versioning, and pushing of container images to the cluster's local registry.

#### 2.1 Target Directory Inspection & Directive Support (`package.yaml`)
When invoked on a target directory, the build engine first checks for a multi-image packaging manifest (`package.yaml` or `package.yml`).

##### A. Package Manifest Directive Structure (`package.yaml`)
```yaml
location: <relative_path | git_url>
branch: <optional_branch>  # Also supports location URL format: https://github.com/org/repo.git#branch
images:
  - name: <image_name>
    path: <relative_path_to_dockerfile>
```
*(Also supports direct sequence syntax `- name: ... path: ...` under `location` or under `packages:` / `images:` keys).*

- **`location` Directive**:
  - **Local Relative Path**: (e.g., `.`, `./services`, `../shared-repo`) Resolved relative to the directory containing `package.yaml`.
  - **Remote Git Repository**: (e.g., `https://github.com/org/repo.git` or `git@github.com:...`). The repository is cloned or pulled into `./.cache/repos/<repo-name>` with the specified `branch` checked out.
- **`images` Sequence**:
  - `name`: Target container image name (e.g., `auth-service`, `instance2-local-build`).
  - `path`: Subdirectory relative to the resolved `location` (or git cloned root) where the `Dockerfile` or `Containerfile` is located.
- **Version Resolution Rule**:
  - Under `<resolved_location>/<path>`:
    - If `VERSION` file is present, leverage its contents as the image version tag.
    - If `--bump <patch|minor|major>` is provided, bump the version and persist it to the `VERSION` file.
    - If `VERSION` is missing but `package.json` has a `.version`, leverage that version.
    - Otherwise, **auto-generate** the version tag (defaulting to `v0.1.0`, or generated via `--git-sha` or `--timestamp`).
- **Missing `package.yaml` Fallback Rule**:
  - If `package.yaml` is absent, the build engine falls back to the **current single-image rule**: inspects `<target-dir>` for `Dockerfile` or `Containerfile`, using the target folder name as image name and reading `<target-dir>/VERSION` or `<target-dir>/package.json` (or auto-generating `v0.1.0`).

#### 2.2 Builder Runtime Detection
Identifies available container builder on the manager node:
1. Host `docker` CLI
2. Host `nerdctl` (containerd CLI)
3. Host `podman`
4. In-cluster builder (Kaniko / BuildKit) if local Docker daemon is absent.

#### 2.3 Versioning & Tagging Logic
The build engine supports flexible versioning strategies across single and multi-image builds:
1. **Semantic Versioning Bumper**:
   - Reads existing version from `VERSION` file, `package.json`, or Git tags.
   - Accepts `--bump patch` (1.0.0 -> 1.0.1), `--bump minor` (1.0.0 -> 1.1.0), or `--bump major` (1.0.0 -> 2.0.0).
2. **Git Commit SHA**:
   - Auto-extracts short commit hash: `git-<short-sha>` (e.g., `git-8a22c87`).
   - Appends `-dirty` if uncommitted changes exist in working tree.
3. **Timestamp Tagging**:
   - Generates date-time stamp: `build-<YYYYMMDD-HHMMSS>`.
4. **Explicit Tag**:
   - User passes `--tag <custom-tag>`.
5. **Latest Pointer**:
   - Automatically maintains the `:latest` tag pointing to the newest successful build unless `--no-latest` is supplied.

#### 2.4 Local Registry Push & Digest Verification
1. Constructs target image reference for each target:
   `<registry-host>:<registry-port>/<project>/<image-name>:<version-tag>`
2. Performs container build with layer caching.
3. Tags and pushes image layers (`<tag>` and `:latest`) to the local registry (NodePort `30500`).
4. Emits list of built images for consumption by deployment pipelines and updates `<target-dir>/.last_built_image`.

**Example Build Invocations**:
```bash
# Single image build using current fallback rule
./bin/k8s-ctl build ./examples/instance2-local-build --bump patch

# Multi-image build using package.yaml directives
./bin/k8s-ctl build ./apps/monorepo --push
```

---

### 3. Module c.1: Declarative Deployment Engine (Kustomize & Git Sync)

The deployment utility (`./scripts/deploy/deploy-app.sh` or `k8s-ctl deploy`) coordinates the transition from source code to running Kubernetes pods.

#### 3.1 Input Source Ingestion
The deployment tool accepts either:
- **A. Local Directory**: `./apps/payment-api`
- **B. Remote Git Repository**: `https://github.com/org/repo.git` or `git@github.com:org/repo.git`
  - Clones or pulls target branch into local cache under `./.cache/repos/<repo-name>/`.
  - Checks out requested branch, tag, or commit hash.

#### 3.2 Pre-Deployment Build Detection
1. The tool inspects the root of the target source for a `Dockerfile` / `Containerfile`.
2. Checks whether `--build` was explicitly passed OR `--skip-build` was passed.
3. If a Dockerfile is detected and `--skip-build` is not provided:
   - Prompts or automatically triggers the **Module b.5 Build Engine**.
   - Produces the newly tagged image in the local registry.
   - Updates the target Kustomize manifest with the new image tag.

#### 3.3 Kustomize Rendering & Overlay Selection
1. Locates `kustomization.yaml` in the target directory (or within `deploy/`, `manifests/`, or `k8s/` subdirectories).
2. Supports environment overlays: `--overlay <dev|staging|prod>`.
3. If an image was built in step 3.2:
   - Uses `kustomize edit set image <old-image-name>=<new-registry-image>:<new-tag>`.
4. Renders and validates synthesized YAML:
   - Client dry-run: `kubectl apply --dry-run=client -k <target-dir>`.
   - Structural linting (optional): validates API versions against cluster capabilities.

#### 3.4 Execution, Rollout Health Verification, & Rollback
1. Applies manifests: `kubectl apply -k <target-dir>`.
2. Monitors deployment rollout:
   ```bash
   kubectl rollout status deployment/<name> -n <namespace> --timeout=180s
   ```
3. **Failure Handling**:
   - If rollout times out or pods enter `CrashLoopBackOff` / `ImagePullBackOff`:
     - Collects failure diagnostics (recent events and termination logs).
     - Prints detailed diagnostic trace.
     - Offers automated rollback: `kubectl rollout undo deployment/<name> -n <namespace>`.

**Example Deployment Invocations**:
```bash
# 1. Deploy local app folder with auto-build and production overlay
./bin/k8s-ctl deploy ./apps/payment-service \
  --overlay prod \
  --namespace payments \
  --build

# 2. Deploy remote Git repository directly
./bin/k8s-ctl deploy https://github.com/myorg/frontend-portal.git \
  --branch main \
  --overlay staging \
  --namespace web
```
