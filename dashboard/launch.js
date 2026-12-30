#!/usr/bin/env node
'use strict';

/*
 * MRCY External Dashboard launcher.
 *
 *   1. Opens a free Cloudflare quick tunnel (https://<random>.trycloudflare.com)
 *      pointing at the local dashboard server.
 *   2. Publishes that public URL into the app's lookup file on GitHub
 *      (server.json in the public connect repo), so the iOS app always finds
 *      the dashboard even though the tunnel URL changes on every start.
 *   3. Starts the dashboard + license server with PUBLIC_URL set.
 *
 * Config: data/config.json (or env vars)
 *   {
 *     "github_token": "ghp_...",                  // or GITHUB_PUBLISH_TOKEN
 *     "github_repo": "owner/mercy-external-connect", // or GITHUB_PUBLISH_REPO
 *     "github_path": "server.json",               // or GITHUB_PUBLISH_PATH
 *     "github_branch": "main",                    // or GITHUB_PUBLISH_BRANCH
 *     "cloudflared": "cloudflared.exe"            // or CLOUDFLARED_BIN / PATH
 *   }
 */

const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');

const ROOT = __dirname;
const DATA_DIR = path.resolve(process.env.DATA_DIR || path.join(ROOT, 'data'));
const PORT = parseInt(process.env.PORT || '8787', 10);
const CONFIG_FILE = path.join(DATA_DIR, 'config.json');

function loadConfig() {
  let fileCfg = {};
  try {
    if (fs.existsSync(CONFIG_FILE)) fileCfg = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
  } catch (err) {
    console.error('[launch] could not read ' + CONFIG_FILE + ': ' + err.message);
  }
  return {
    githubToken: process.env.GITHUB_PUBLISH_TOKEN || fileCfg.github_token || '',
    githubRepo: process.env.GITHUB_PUBLISH_REPO || fileCfg.github_repo || '',
    githubPath: process.env.GITHUB_PUBLISH_PATH || fileCfg.github_path || 'server.json',
    githubBranch: process.env.GITHUB_PUBLISH_BRANCH || fileCfg.github_branch || 'main',
    cloudflared: process.env.CLOUDFLARED_BIN || fileCfg.cloudflared || 'cloudflared.exe'
  };
}

function findCloudflared(cfg) {
  const candidates = [
    cfg.cloudflared,
    path.join(ROOT, 'cloudflared.exe'),
    path.join(ROOT, 'bin', 'cloudflared.exe'),
    path.join(ROOT, 'bin', 'cloudflared'),
    'cloudflared'
  ];
  for (const c of candidates) {
    if (!c) continue;
    if (c === 'cloudflared') return c;
    if (fs.existsSync(c)) return c;
    if (fs.existsSync(path.join(ROOT, c))) return path.join(ROOT, c);
  }
  return null;
}

async function ghRequest(token, method, urlPath, body) {
  const res = await fetch('https://api.github.com' + urlPath, {
    method,
    headers: {
      Authorization: 'Bearer ' + token,
      'User-Agent': 'mercy-dashboard-launcher',
      Accept: 'application/vnd.github+json',
      'Content-Type': 'application/json'
    },
    body: body ? JSON.stringify(body) : undefined
  });
  const text = await res.text();
  let json = null;
  try { json = text ? JSON.parse(text) : null; } catch (_) { json = null; }
  return { ok: res.ok, status: res.status, json, text };
}

async function publishLookupUrl(cfg, publicUrl) {
  if (!cfg.githubToken || !cfg.githubRepo) {
    console.log('[launch] GitHub publish not configured (data/config.json) — skipping lookup update.');
    return false;
  }
  const apiPath = `/repos/${cfg.githubRepo}/contents/${encodeURIComponent(cfg.githubPath).replace(/%2F/g, '/')}`;
  const content = Buffer.from(JSON.stringify({
    license_server_url: publicUrl,
    updated_at: new Date().toISOString()
  }, null, 2) + '\n', 'utf8').toString('base64');

  const existing = await ghRequest(cfg.githubToken, 'GET', `${apiPath}?ref=${encodeURIComponent(cfg.githubBranch)}`, null);
  const body = {
    message: 'Update dashboard URL (' + new Date().toISOString() + ')',
    content,
    branch: cfg.githubBranch
  };
  if (existing.ok && existing.json && existing.json.sha) body.sha = existing.json.sha;

  const put = await ghRequest(cfg.githubToken, 'PUT', apiPath, body);
  if (!put.ok) {
    console.error('[launch] GitHub publish failed: HTTP ' + put.status + ' ' + (put.json && put.json.message ? put.json.message : put.text));
    return false;
  }
  console.log('[launch] Published lookup URL to ' + cfg.githubRepo + '/' + cfg.githubPath);
  return true;
}

function findSsh() {
  const candidates = [
    process.env.SSH_BIN,
    'C:\\Windows\\System32\\OpenSSH\\ssh.exe',
    '/usr/bin/ssh',
    'ssh'
  ];
  for (const c of candidates) {
    if (!c) continue;
    if (c === 'ssh') return c;
    if (fs.existsSync(c)) return c;
  }
  return 'ssh';
}

function spawnAndFindUrl(cmd, args, pattern, label, timeoutMs) {
  return new Promise((resolve) => {
    console.log('[launch] Starting ' + label + ' ...');
    let child;
    try {
      child = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    } catch (err) {
      console.log('[launch] ' + label + ' failed to start: ' + err.message);
      resolve({ url: null, child: null });
      return;
    }
    let done = false;
    let buffer = '';
    const timer = setTimeout(() => {
      if (done) return;
      done = true;
      console.log('[launch] ' + label + ' did not report a URL within ' + Math.round(timeoutMs / 1000) + 's.');
      resolve({ url: null, child });
    }, timeoutMs);

    const inspect = (chunk) => {
      buffer += chunk.toString().replace(/\u001b\[[0-9;?]*[a-zA-Z]/g, '');
      const match = pattern.exec(buffer);
      if (match && !done) {
        done = true;
        clearTimeout(timer);
        resolve({ url: match[0], child });
      }
    };
    child.stdout.on('data', inspect);
    child.stderr.on('data', inspect);
    child.on('error', (err) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      console.log('[launch] ' + label + ' failed: ' + err.message);
      resolve({ url: null, child: null });
    });
    child.on('exit', (code) => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve({ url: null, child: null });
      } else {
        console.log('[launch] ' + label + ' exited (code ' + code + ')');
      }
    });
  });
}

async function startTunnel(cfg, options = {}) {
  const skipCloudflare = options.skipCloudflare === true;
  // 1) Cloudflare quick tunnel first: its certificate chain is trusted on
  //    every iOS version. HTTP/2 is more reliable than QUIC on some ISP
  //    networks. New quick-tunnel hostnames occasionally fail to get a DNS
  //    record (NXDOMAIN); activateTunnel then switches to the fallback below.
  const bin = findCloudflared(cfg);
  if (bin && !skipCloudflare) {
    const cf = await spawnAndFindUrl(
      bin,
      ['tunnel', '--url', `http://127.0.0.1:${PORT}`, '--no-autoupdate', '--protocol', 'http2'],
      /https:\/\/(?!api\.)[a-z0-9-]+\.trycloudflare\.com/,
      'Cloudflare quick tunnel',
      40000
    );
    if (cf.url) return cf;
    try { if (cf.child) cf.child.kill(); } catch (_) {}
  }

  // 2) localhost.run over SSH: HTTPS (trusted certificate), no account needed.
  if (!skipCloudflare) {
    const lhr = await spawnAndFindUrl(
      findSsh(),
      [
        '-T',
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ExitOnForwardFailure=yes',
        '-R', `80:127.0.0.1:${PORT}`,
        'nokey@localhost.run'
      ],
      /https:\/\/[a-z0-9-]+\.app\.lhr\.life/,
      'localhost.run tunnel',
      30000
    );
    if (lhr.url) return lhr;
    try { if (lhr.child) lhr.child.kill(); } catch (_) {}
  }

  // 3) Serveo over SSH fallback (works without any account).
  if (!skipCloudflare) {
    const serveo = await spawnAndFindUrl(
      findSsh(),
      [
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ExitOnForwardFailure=yes',
        '-R', `80:127.0.0.1:${PORT}`,
        'serveo.net'
      ],
      /https:\/\/[a-z0-9-]+\.serveousercontent\.com/,
      'Serveo SSH tunnel',
      30000
    );
    if (serveo.url) return serveo;
    try { if (serveo.child) serveo.child.kill(); } catch (_) {}
  }

  // Fallback-only mode (Cloudflare quick tunnel DNS not ready): Serveo is
  // the fastest SSH HTTPS tunnel, localhost.run is the last resort.
  if (skipCloudflare) {
    const serveo = await spawnAndFindUrl(
      findSsh(),
      [
        '-T',
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ExitOnForwardFailure=yes',
        '-R', `80:127.0.0.1:${PORT}`,
        'serveo.net'
      ],
      /https:\/\/[a-z0-9-]+\.serveousercontent\.com/,
      'Serveo SSH tunnel',
      30000
    );
    if (serveo.url) return serveo;
    try { if (serveo.child) serveo.child.kill(); } catch (_) {}

    const lhr = await spawnAndFindUrl(
      findSsh(),
      [
        '-T',
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ExitOnForwardFailure=yes',
        '-R', `80:127.0.0.1:${PORT}`,
        'nokey@localhost.run'
      ],
      /https:\/\/[a-z0-9-]+\.app\.lhr\.life/,
      'localhost.run tunnel',
      30000
    );
    if (lhr.url) return lhr;
    try { if (lhr.child) lhr.child.kill(); } catch (_) {}
  }

  console.log('[launch] No public tunnel available - running local-only.');
  return { url: null, child: null };
}

async function waitForTunnel(healthUrl, seconds) {
  const host = (() => { try { return new URL(healthUrl).hostname; } catch (_) { return ''; } })();
  const deadline = Date.now() + seconds * 1000;
  while (Date.now() < deadline) {
    // 1) Direct health check.
    try {
      const res = await fetch(healthUrl + '?t=' + Date.now(), { signal: AbortSignal.timeout(6000) });
      if (res.ok) return true;
    } catch (_) { /* not ready yet */ }

    // 2) Some local routers / ISP resolvers are slow (or refuse) to resolve
    //    fresh quick-tunnel hostnames. If public DNS (DoH) already resolves
    //    the hostname and the local server answers, the tunnel is live for
    //    the phones even when this PC cannot resolve it directly.
    if (host) {
      try {
        const doh = await fetch('https://cloudflare-dns.com/dns-query?name=' + encodeURIComponent(host) + '&type=A', {
          headers: { accept: 'application/dns-json' },
          signal: AbortSignal.timeout(6000)
        });
        if (doh.ok) {
          const json = await doh.json();
          const hasAnswer = json && json.Status === 0 && Array.isArray(json.Answer) && json.Answer.some((a) => a.type === 1 || a.type === 28);
          if (hasAnswer) {
            try {
              const local = await fetch('http://127.0.0.1:' + PORT + '/api/v1/health', { signal: AbortSignal.timeout(4000) });
              if (local.ok) return true;
            } catch (_) { /* local not up yet */ }
          }
        }
      } catch (_) { /* ignore */ }
    }
    await new Promise((r) => setTimeout(r, 1500));
  }
  return false;
}

function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }

function waitForExit(child) {
  return new Promise((resolve) => {
    if (!child || child.exitCode !== null) { resolve(); return; }
    let done = false;
    const finish = () => { if (done) return; done = true; resolve(); };
    child.once('exit', finish);
    child.once('error', finish);
  });
}

const PUBLIC_URL_FILE = path.join(DATA_DIR, 'public_url.txt');

async function activateTunnel(cfg, tunnel) {
  fs.writeFileSync(PUBLIC_URL_FILE, tunnel && tunnel.url ? tunnel.url : '', 'utf8');
  if (!tunnel || !tunnel.url) return false;
  // Quick-tunnel DNS can take a while to appear publicly; wait longer so
  // the lookup file is always republished on the first successful check.
  const reachable = await waitForTunnel(tunnel.url + '/api/v1/health', 75);
  if (!reachable) {
    console.log('[launch] Tunnel not reachable yet: ' + tunnel.url + ' - restarting tunnel');
    try { if (tunnel.child) tunnel.child.kill(); } catch (_) {}
    return false;
  }
  const published = await publishLookupUrl(cfg, tunnel.url);
  if (published) {
    console.log('[launch] Live: ' + tunnel.url + ' (app lookup updated)');
  } else {
    console.log('[launch] Public URL: ' + tunnel.url + ' (lookup not updated - use this URL manually)');
  }
  // Keep the reachable tunnel alive even when the GitHub lookup update fails.
  return true;
}

(async () => {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const cfg = loadConfig();

  const env = Object.assign({}, process.env, { PORT: String(PORT), DATA_DIR });
  const server = spawn(process.execPath, [path.join(ROOT, 'server.js')], { env, stdio: 'inherit' });

  let tunnel = { url: null, child: null };
  let shuttingDown = false;

  const shutdown = () => {
    shuttingDown = true;
    try { server.kill(); } catch (_) {}
    try { if (tunnel.child) tunnel.child.kill(); } catch (_) {}
    process.exit(0);
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
  server.on('exit', (code) => {
    try { if (tunnel.child) tunnel.child.kill(); } catch (_) {}
    process.exit(code || 0);
  });

  console.log('');
  console.log('==============================================================');
  console.log('  MRCY EXTERNAL DASHBOARD');
  console.log('  Local dashboard : http://localhost:' + PORT);
  console.log('  Public URL      : connecting...');
  console.log('==============================================================');
  console.log('');

  // Tunnel supervisor: opens the public tunnel and reconnects automatically
  // whenever it drops (free tunnels expire), republishing the new URL so the
  // app always follows the live dashboard.
  let useFallbackTunnel = process.env.MRCY_TUNNEL_MODE === 'ssh' || cfg.prefer_ssh_tunnel === true;
  for (;;) {
    if (shuttingDown) break;
    tunnel = await startTunnel(cfg, { skipCloudflare: useFallbackTunnel });
    const live = await activateTunnel(cfg, tunnel);
    if (!live) {
      // The primary quick-tunnel URL was not reachable (DNS NXDOMAIN etc.).
      // Prefer the SSH HTTPS fallback on the next attempt.
      useFallbackTunnel = true;
      await sleep(3000);
      continue;
    }
    if (tunnel && tunnel.child) {
      await waitForExit(tunnel.child);
      if (!shuttingDown) console.log('[launch] Tunnel closed - reconnecting...');
    }
    await sleep(3000);
  }
})();
