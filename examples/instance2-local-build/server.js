const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = process.env.PORT || 8080;
const NODE_NAME = process.env.NODE_NAME || 'unknown-node';
const POD_NAME = process.env.POD_NAME || 'unknown-pod';
const POD_IP = process.env.POD_IP || '127.0.0.1';
const APP_VERSION = process.env.APP_VERSION || require('./package.json').version || '0.1.0';

const CONFIG_PATH = path.join('/app', 'config', 'app-settings.json');
const SHARED_DIR = path.join('/app', 'shared-data');

// Ensure shared directory exists
try {
  if (!fs.existsSync(SHARED_DIR)) {
    fs.mkdirSync(SHARED_DIR, { recursive: true });
  }
} catch (e) {
  console.warn('Could not initialize shared directory:', e.message);
}

// Helper to read mounted ConfigMap
function getSharedConfig() {
  try {
    if (fs.existsSync(CONFIG_PATH)) {
      return JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf-8'));
    }
  } catch (e) {
    return { error: 'Failed to parse config: ' + e.message };
  }
  return { status: 'ConfigMap not mounted at ' + CONFIG_PATH };
}

// Helper to list files from shared Longhorn RWX volume
function getSharedFiles() {
  try {
    if (!fs.existsSync(SHARED_DIR)) return [];
    const files = fs.readdirSync(SHARED_DIR);
    return files.map(file => {
      const filePath = path.join(SHARED_DIR, file);
      const stat = fs.statSync(filePath);
      let content = null;
      try {
        content = JSON.parse(fs.readFileSync(filePath, 'utf-8'));
      } catch (err) {
        content = { raw: fs.readFileSync(filePath, 'utf-8') };
      }
      return {
        filename: file,
        sizeBytes: stat.size,
        modified: stat.mtime.toISOString(),
        data: content
      };
    });
  } catch (e) {
    return [{ error: e.message }];
  }
}

const server = http.createServer((req, res) => {
  // Liveness & readiness probes
  if (req.url === '/healthz') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ status: 'ok', version: APP_VERSION }));
  }

  const clientIp = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  const host = req.headers['x-forwarded-host'] || req.headers['host'];
  const proto = req.headers['x-forwarded-proto'] || 'http';

  // API 1: Return Application & Cluster Info
  if (req.url === '/api/info') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({
      service: 'instance2-local-build',
      version: APP_VERSION,
      cluster: {
        node: NODE_NAME,
        pod: POD_NAME,
        podIp: POD_IP
      },
      client: { ip: clientIp, host: host, proto: proto },
      sharedConfig: getSharedConfig(),
      sharedStorage: {
        path: SHARED_DIR,
        fileCount: getSharedFiles().length
      },
      timestamp: new Date().toISOString()
    }, null, 2));
  }

  // API 2: List Shared Files (GET) or Add Shared File (POST)
  if (req.url === '/api/shared-files') {
    if (req.method === 'POST') {
      let body = '';
      req.on('data', chunk => { body += chunk; });
      req.on('end', () => {
        try {
          const payload = body ? JSON.parse(body) : {};
          const noteTitle = (payload.title || 'Note').replace(/[^a-zA-Z0-9_-]/g, '_');
          const filename = `${Date.now()}-${noteTitle}.json`;
          const filePath = path.join(SHARED_DIR, filename);

          const record = {
            title: payload.title || 'Untitled',
            message: payload.message || 'No content provided',
            createdBy: {
              replicaPod: POD_NAME,
              node: NODE_NAME,
              podIp: POD_IP
            },
            clientIp: clientIp,
            createdAt: new Date().toISOString()
          };

          fs.writeFileSync(filePath, JSON.stringify(record, null, 2));
          res.writeHead(201, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ success: true, file: filename, record }));
        } catch (err) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ error: err.message }));
        }
      });
      return;
    }

    // GET /api/shared-files
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify(getSharedFiles(), null, 2));
  }

  // Handle HTML Form Submission (POST /add-note)
  if (req.url === '/add-note' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      try {
        const params = new URLSearchParams(body);
        const title = params.get('title') || 'Dashboard Note';
        const message = params.get('message') || 'Hello from shared storage';
        const filename = `${Date.now()}-${title.replace(/[^a-zA-Z0-9_-]/g, '_')}.json`;
        const filePath = path.join(SHARED_DIR, filename);

        const record = {
          title,
          message,
          createdBy: {
            replicaPod: POD_NAME,
            node: NODE_NAME,
            podIp: POD_IP
          },
          clientIp,
          createdAt: new Date().toISOString()
        };

        fs.writeFileSync(filePath, JSON.stringify(record, null, 2));
      } catch (err) {
        console.error('Failed to write note:', err);
      }
      // Redirect back to dashboard
      res.writeHead(302, { 'Location': '/' });
      res.end();
    });
    return;
  }

  // Main HTML Portal
  const config = getSharedConfig();
  const sharedFiles = getSharedFiles();

  const filesHtml = sharedFiles.length === 0
    ? '<p style="color: #64748b; font-style: italic;">No shared records written yet. Submit one below!</p>'
    : sharedFiles.map(f => {
        const d = f.data || {};
        const author = d.createdBy ? `${d.createdBy.replicaPod} (${d.createdBy.node})` : 'unknown';
        return `
          <div style="background:#0f172a; padding:12px; border-radius:8px; margin-bottom:10px; border-left:4px solid #10b981;">
            <div style="display:flex; justify-content:space-between; align-items:center;">
              <strong style="color:#38bdf8;">${d.title || f.filename}</strong>
              <span style="font-size:11px; color:#94a3b8;">${d.createdAt || f.modified}</span>
            </div>
            <p style="margin:6px 0; color:#f1f5f9;">${d.message || d.raw || ''}</p>
            <div style="font-size:12px; color:#6ee7b7;">Written by Replica: <strong>${author}</strong></div>
          </div>
        `;
      }).join('');

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Instance 2: Multi-Replica Shared Storage & Config Demo</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; background: #090d16; color: #f8fafc; margin: 0; padding: 40px; }
    .card { background: #131d2e; border-radius: 12px; padding: 32px; max-width: 900px; margin: 0 auto; box-shadow: 0 10px 25px rgba(0,0,0,0.5); border: 1px solid #1e293b; }
    h1 { color: #34d399; margin-top: 0; display: flex; align-items: center; gap: 10px; }
    .badge { background: #059669; color: white; font-size: 12px; padding: 4px 10px; border-radius: 9999px; font-weight: bold; text-transform: uppercase; }
    .grid { display: grid; grid-template-columns: 220px 1fr; gap: 10px; margin-top: 15px; font-size: 14px; }
    .label { color: #94a3b8; font-weight: 600; }
    .val { color: #f1f5f9; word-break: break-all; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
    .section-title { margin-top: 24px; margin-bottom: 12px; color: #cbd5e1; font-size: 16px; border-bottom: 1px solid #334155; padding-bottom: 6px; }
    pre { background: #0f172a; padding: 12px; border-radius: 6px; overflow-x: auto; color: #38bdf8; font-size: 13px; margin: 0; }
    input, textarea { width: 100%; box-sizing: border-box; background: #0f172a; border: 1px solid #334155; color: #f8fafc; padding: 8px 12px; border-radius: 6px; margin-top: 4px; margin-bottom: 12px; font-family: inherit; }
    button { background: #10b981; color: white; border: none; padding: 10px 18px; border-radius: 6px; font-weight: bold; cursor: pointer; }
    button:hover { background: #059669; }
  </style>
</head>
<body>
  <div class="card">
    <h1>
      Instance 2: Multi-Replica Service
      <span class="badge">RWX Storage & ConfigMap</span>
    </h1>
    <p style="color: #94a3b8;">Demonstrating multi-replica shared persistent storage (Longhorn ReadWriteMany RWX) and shared application configuration (ConfigMap).</p>
    
    <div class="section-title">Serving Replica Identity (Reload page to see different replicas)</div>
    <div class="grid">
      <div class="label">Responding Pod Instance:</div>
      <div class="val" style="color:#38bdf8; font-weight:bold;">${POD_NAME}</div>
      <div class="label">Scheduled Worker Node:</div>
      <div class="val">${NODE_NAME} (IP: ${POD_IP})</div>
      <div class="label">Application Version:</div>
      <div class="val">${APP_VERSION}</div>
    </div>

    <div class="section-title">1. Shared Configuration (Mounted Read-Only from ConfigMap: <code>instance2-config</code>)</div>
    <pre>${JSON.stringify(config, null, 2)}</pre>

    <div class="section-title">2. Shared Persistent Storage (Longhorn RWX PVC: <code>instance2-shared-pvc</code>)</div>
    <p style="color:#94a3b8; font-size:13px; margin-top:0;">Files written to <code>/app/shared-data</code> are instantly accessible across ALL pod replicas simultaneously.</p>
    
    <div style="max-height: 250px; overflow-y: auto; background: #1e293b; padding: 12px; border-radius: 8px; margin-bottom: 18px;">
      ${filesHtml}
    </div>

    <div class="section-title">Submit a Record to Shared Volume</div>
    <form method="POST" action="/add-note">
      <label style="font-size:13px; color:#94a3b8;">Note Title:</label>
      <input type="text" name="title" placeholder="e.g. Test note from web" required />
      
      <label style="font-size:13px; color:#94a3b8;">Message Content:</label>
      <textarea name="message" rows="3" placeholder="This note will be written by ${POD_NAME} to the shared Longhorn volume..." required></textarea>
      
      <button type="submit">Write to Shared Longhorn Volume</button>
    </form>
  </div>
</body>
</html>`;

  res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
  res.end(html);
});

server.listen(PORT, '0.0.0.0', () => {
  console.log(`Instance 2 (RWX & ConfigMap) listening on port ${PORT} (pod: ${POD_NAME}, node: ${NODE_NAME})`);
});
