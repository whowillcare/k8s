const http = require("http");
const os = require("os");

const PORT = parseInt(process.env.PORT || "8080", 10);
const APP_TITLE = process.env.APP_TITLE || "K8s Helm + Cloudflare Tunnel Demo";
const APP_VERSION = process.env.APP_VERSION || "0.1.0";
const POD_NAME = process.env.POD_NAME || os.hostname();
const POD_NAMESPACE = process.env.POD_NAMESPACE || "tunnel-demo";
const NODE_NAME = process.env.NODE_NAME || "unknown";
const SERVICE_HOST = process.env.SERVICE_HOST || "tunnel-demo.tunnel-demo.svc.cluster.local:80";

function escapeHtml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function collectInfo(req) {
  return {
    app: APP_TITLE,
    version: APP_VERSION,
    podName: POD_NAME,
    namespace: POD_NAMESPACE,
    nodeName: NODE_NAME,
    internalService: SERVICE_HOST,
    requestHost: req.headers.host || "",
    clientIp: req.headers["cf-connecting-ip"] || req.headers["x-forwarded-for"] || req.socket.remoteAddress || "",
    cfRay: req.headers["cf-ray"] || "direct-cluster-access",
    cfCountry: req.headers["cf-ipcountry"] || "N/A",
    timestamp: new Date().toISOString()
  };
}

const server = http.createServer((req, res) => {
  if (req.url === "/healthz") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ status: "ok" }));
    return;
  }

  const info = collectInfo(req);

  if (req.url === "/api/info") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify(info, null, 2));
    return;
  }

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>${escapeHtml(info.app)}</title>
  <style>
    :root { color-scheme: dark; }
    body {
      margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #0b1020; color: #e6edf3; display: flex; align-items: center; justify-content: center;
      min-height: 100vh; padding: 24px;
    }
    .card {
      max-width: 720px; width: 100%; background: #131b2e; border: 1px solid #263452;
      border-radius: 14px; padding: 28px; box-shadow: 0 20px 50px rgba(0,0,0,0.45);
    }
    .badge {
      display: inline-block; background: #1d4ed8; color: #dbeafe; font-size: 12px;
      font-weight: 600; padding: 4px 10px; border-radius: 999px; margin-bottom: 12px;
    }
    h1 { margin: 0 0 8px; font-size: 24px; }
    p.sub { margin: 0 0 22px; color: #94a3b8; font-size: 14px; }
    table { width: 100%; border-collapse: collapse; }
    td { padding: 10px 12px; border-bottom: 1px solid #1e293b; font-size: 14px; }
    td.key { color: #94a3b8; width: 38%; font-weight: 500; }
    td.val { color: #f8fafc; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; word-break: break-all; }
    .footer { margin-top: 18px; font-size: 12px; color: #64748b; }
    a { color: #60a5fa; text-decoration: none; }
  </style>
</head>
<body>
  <div class="card">
    <span class="badge">Helm + On-Demand Build + Cloudflare Tunnel</span>
    <h1>${escapeHtml(info.app)}</h1>
    <p class="sub">Served directly from an internal Kubernetes ClusterIP Service via cloudflared.</p>
    <table>
      <tr><td class="key">App Version</td><td class="val">${escapeHtml(info.version)}</td></tr>
      <tr><td class="key">Pod Name</td><td class="val">${escapeHtml(info.podName)}</td></tr>
      <tr><td class="key">Namespace</td><td class="val">${escapeHtml(info.namespace)}</td></tr>
      <tr><td class="key">Worker Node</td><td class="val">${escapeHtml(info.nodeName)}</td></tr>
      <tr><td class="key">Internal K8s Service</td><td class="val">${escapeHtml(info.internalService)}</td></tr>
      <tr><td class="key">Request Host</td><td class="val">${escapeHtml(info.requestHost)}</td></tr>
      <tr><td class="key">Client IP</td><td class="val">${escapeHtml(info.clientIp)}</td></tr>
      <tr><td class="key">Cloudflare Ray / Country</td><td class="val">${escapeHtml(info.cfRay)} (${escapeHtml(info.cfCountry)})</td></tr>
      <tr><td class="key">Timestamp</td><td class="val">${escapeHtml(info.timestamp)}</td></tr>
    </table>
    <div class="footer">JSON endpoint: <a href="/api/info">/api/info</a> | Health probe: <a href="/healthz">/healthz</a></div>
  </div>
</body>
</html>`;

  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(html);
});

server.listen(PORT, "0.0.0.0", () => {
  console.log(`Server listening on 0.0.0.0:${PORT}`);
});
