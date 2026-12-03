# Instance 3: On-Demand Build + Helm Install + Cloudflare Tunnel & DNS

This example demonstrates a complete zero-public-port workflow:
1. **On-Demand Container Build**: `package.yaml` checks the cluster registry (`${REGISTRY_HOST}:${REGISTRY_PORT}/library/tunnel-demo:v0.1.0`) and builds/pushes only when the tag is missing (or when `--build` is passed).
2. **Helm Chart Deployment**: Installs `./chart` into namespace `tunnel-demo` with an internal-only `ClusterIP` Service (`http://tunnel-demo.tunnel-demo.svc.cluster.local:80`) — no `NodePort`, `LoadBalancer`, or public `Ingress` needed. `./chart/values.yaml` uses a portable `library/tunnel-demo` repository and inherits `global.imageRegistry` automatically from `./config/nodes.env` (never hardcoding a cluster registry IP).
3. **Cloudflare Tunnel (`cloudflared`) & DNS**: Reads `CF_API_TOKEN` and `CF_DOMAIN` from `./config/dns.env`, initializes `cloudflared` in the cluster, routes `tunnel-demo.${CF_DOMAIN}` to the internal Service, and creates/updates the proxied Cloudflare `CNAME` record automatically.

---

## 1. Prerequisites

Configure `./config/dns.env` (see `./config/dns.env.example`):

```bash
cp ./config/dns.env.example ./config/dns.env
chmod 600 ./config/dns.env
# Edit ./config/dns.env with:
#   CF_API_TOKEN="..."
#   CF_DOMAIN="yourdomain.com"
#   CF_TUNNEL_NAME="k8s-platform-tunnel"
```

Verify Cloudflare credentials and zones (read-only):
```bash
./bin/k8s-ctl tunnel check
```

---

## 2. Deploy Everything in One Command

```bash
# Uses tunnel-demo.${CF_DOMAIN} from ./config/dns.env
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel

# Or override the public hostname on the command line:
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel --hostname demo.yourdomain.com
```

### Useful Deployment Variations
```bash
# Force rebuild even if v0.1.0 already exists in the local registry:
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel --build

# Deploy Helm app locally without enabling/updating Cloudflare Tunnel:
./bin/k8s-ctl deploy ./examples/instance3-helm-cloudflare-tunnel --no-tunnel
```

---

## 3. Verify & Visit

```bash
# Inspect tunnel pods, ID, and active routes
./bin/k8s-ctl tunnel status

# Inspect Helm release and internal ClusterIP service
helm list -n tunnel-demo
kubectl get pods,svc -n tunnel-demo

# Visit via Cloudflare DNS (HTTPS terminated at Cloudflare edge)
curl -s https://tunnel-demo.yourdomain.com/api/info | jq .
```

---

## 4. Clean Teardown

```bash
# Removes the tunnel route + DNS CNAME and uninstalls the Helm release:
./bin/k8s-ctl undeploy ./examples/instance3-helm-cloudflare-tunnel

# Or keep the tunnel route and only uninstall the Helm release:
./bin/k8s-ctl undeploy ./examples/instance3-helm-cloudflare-tunnel --keep-tunnel
```
