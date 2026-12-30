#!/usr/bin/env node
'use strict';

/*
 * Mercy External — Admin Dashboard + License Server
 * Zero npm dependencies (Node.js 18+). Run: node server.js
 *
 * Public API (used by the iOS app's MercyLicenseAPI):
 *   POST /api/v1/licenses/activate
 *   POST /api/v1/licenses/verify
 *   POST /api/v1/licenses/deactivate
 *   GET  /api/v1/app/update
 *   GET  /updates/<file>
 *
 * Admin API (used by the bundled web dashboard):
 *   POST /api/admin/login, /api/admin/logout
 *   GET  /api/admin/overview
 *   GET|POST /api/admin/keys ; PATCH|DELETE /api/admin/keys/<key>
 *   GET  /api/admin/activity
 *   GET|PUT /api/admin/update ; POST /api/admin/update/upload
 *   GET|POST /api/admin/settings ; POST /api/admin/password
 */

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const zlib = require('zlib');

const ROOT = __dirname;
const PUBLIC_DIR = path.join(ROOT, 'public');
const DATA_DIR = path.resolve(process.env.DATA_DIR || path.join(ROOT, 'data'));
const UPDATES_DIR = path.join(DATA_DIR, 'updates');
const FILES_DIR = path.join(DATA_DIR, 'files');
const DB_FILE = path.join(DATA_DIR, 'db.json');
const PORT = parseInt(process.env.PORT || '8787', 10);
const HOST = process.env.HOST || '0.0.0.0';

const PRODUCT_ID = 'mercy_external';
const DEFAULT_HMAC_SECRET = 'MERCY-LICENSE-SIGNING-SECRET-CHANGE-ME';
const DEFAULT_ADMIN_PASSWORD = process.env.ADMIN_PASSWORD || 'mercy-admin';
const LIFETIME_EXPIRY = '2099-12-31T23:59:59Z';
const MAX_ACTIVITY = 3000;
const KEY_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

fs.mkdirSync(UPDATES_DIR, { recursive: true });
fs.mkdirSync(FILES_DIR, { recursive: true });

// ---------------------------------------------------------------------------
// Games & feature sections (MRCY IPA MANAGEMENT)
// ---------------------------------------------------------------------------

const SECTION_DEFS = [
  { key: 'm', label: 'M', title: 'M', hint: 'Main features - MDRAG, MBODY, MLOG, drag, head, body, magic, A-Z' },
  { key: 'hologram', label: 'HOLOGRAMS', title: 'Holograms', hint: 'Location, Prefire & Hologram options' },
  { key: 'modes', label: 'MODE SKINS', title: 'Mode Skins', hint: 'Bundle files, skins & modes' },
  { key: 'extras', label: 'EXTRAS', title: 'Extras', hint: 'Extra tools & options' }
];
const SECTION_KEYS = SECTION_DEFS.map((s) => s.key);
// Sections used before the MRCY EXTERNAL layout; their features move into M.
const LEGACY_SECTION_KEYS = ['mdrag', 'mbody', 'mlog', 'new_features', 'feature_updates'];

function emptySections() {
  const sections = {};
  for (const key of SECTION_KEYS) sections[key] = [];
  return sections;
}

function newId(prefix) {
  return prefix + '_' + crypto.randomBytes(6).toString('hex');
}

function defaultGames() {
  return {
    free_fire_normal: {
      id: 'free_fire_normal',
      title: 'Free Fire Normal',
      subtitle: 'Free Fire Global · online injectors',
      category: 'free_fire_india',
      bundle_id: 'com.dts.freefireth',
      sections: emptySections()
    },
    free_fire_max: {
      id: 'free_fire_max',
      title: 'Free Fire MAX',
      subtitle: 'Free Fire MAX · online injectors',
      category: 'pubg_mobile',
      bundle_id: 'com.dts.freefiremax',
      sections: emptySections()
    }
  };
}

function normalizeGame(id, raw, fallback) {
  const base = fallback || { id, title: id, subtitle: '', category: '', bundle_id: '', sections: emptySections() };
  const game = {
    id,
    title: (raw && typeof raw.title === 'string' && raw.title) || base.title,
    subtitle: (raw && typeof raw.subtitle === 'string') ? raw.subtitle : base.subtitle,
    category: (raw && typeof raw.category === 'string' && raw.category) || base.category,
    bundle_id: (raw && typeof raw.bundle_id === 'string' && raw.bundle_id) || base.bundle_id || '',
    sections: emptySections()
  };
  // Older dashboard data stored an obsolete MAX bundle id; normalize it.
  if (game.bundle_id === 'com.dts.firemax') game.bundle_id = 'com.dts.freefiremax';
  const src = raw && raw.sections ? raw.sections : {};
  for (const key of SECTION_KEYS) {
    const list = Array.isArray(src[key]) ? src[key] : [];
    if (key === 'm') {
      for (const legacy of LEGACY_SECTION_KEYS) {
        if (Array.isArray(src[legacy])) list.push(...src[legacy]);
      }
    }
    game.sections[key] = list.filter((f) => f && typeof f === 'object').map((f) => ({
      id: String(f.id || newId('f')),
      name: String(f.name || 'Unnamed feature'),
      description: String(f.description || ''),
      version: String(f.version || ''),
      tag: String(f.tag || f.subtitle || ''),
      url: String(f.url || ''),
      file: String(f.file || ''),
      enabled: f.enabled !== false,
      created_at: f.created_at || nowIso(),
      updated_at: f.updated_at || f.created_at || nowIso()
    }));
  }
  return game;
}

function normalizeGames(raw) {
  const base = defaultGames();
  const out = {};
  const ids = new Set(Object.keys(base).concat(Object.keys(raw && typeof raw === 'object' ? raw : {})));
  for (const id of ids) {
    if (raw && raw[id]) {
      out[id] = normalizeGame(id, raw[id], base[id]);
    } else {
      out[id] = base[id];
    }
  }
  return out;
}

function findGame(gid) {
  return db.games && db.games[gid] ? db.games[gid] : null;
}

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------

function emptyDb() {
  return {
    settings: {
      adminSalt: null,
      adminHash: null,
      hmacSecret: null,
      publicUrl: ''
    },
    keys: [],
    resellers: [],
    activity: [],
    games: defaultGames(),
    update: {
      enabled: false,
      version: '',
      build: 0,
      name: '',
      message: '',
      url: '',
      file: '',
      required: false,
      updated_at: '',
      history: []
    }
  };
}

function normalizeDb(parsed) {
  const base = emptyDb();
  const out = Object.assign(base, parsed || {});
  out.settings = Object.assign(base.settings, (parsed && parsed.settings) || {});
  out.update = Object.assign(base.update, (parsed && parsed.update) || {});
  if (!Array.isArray(out.update.history)) out.update.history = [];
  out.keys = Array.isArray(parsed && parsed.keys) ? parsed.keys : [];
  out.resellers = Array.isArray(parsed && parsed.resellers) ? parsed.resellers : [];
  out.activity = Array.isArray(parsed && parsed.activity) ? parsed.activity : [];
  out.games = normalizeGames(parsed && parsed.games);
  return out;
}

function findReseller(id) {
  return (db.resellers || []).find((r) => r.id === id) || null;
}

function normalizeResellerCode(value) {
  return String(value == null ? '' : value).trim().toUpperCase();
}

function findResellerByCode(code) {
  const c = normalizeResellerCode(code);
  if (!c) return null;
  return (db.resellers || []).find((r) => normalizeResellerCode(r.access_code) === c) || null;
}

function addKeysFor(body, resellerName, resellerId, req) {
  const count = Math.min(200, Math.max(1, parseInt(body.count || 1, 10) || 1));
  const maxDevices = Math.max(1, parseInt(body.max_devices || 1, 10) || 1);
  let expiresAt;
  if (body.expires_at === 'lifetime' || body.duration_days === 0 || body.duration_days === '0' || body.duration_days === 'lifetime') {
    expiresAt = LIFETIME_EXPIRY;
  } else if (body.expires_at) {
    const t = Date.parse(body.expires_at);
    if (isNaN(t)) return { error: 'Invalid expiry date' };
    expiresAt = isoSeconds(t);
  } else {
    const days = Math.max(1, parseInt(body.duration_days || 30, 10) || 30);
    expiresAt = isoSeconds(Date.now() + days * 24 * 60 * 60 * 1000);
  }
  const prefix = body.prefix || 'MERCY';
  const created = [];
  for (let i = 0; i < count; i++) {
    let value = generateKeyValue(prefix);
    while (findKey(value)) value = generateKeyValue(prefix);
    const entry = {
      key: value,
      status: 'active',
      created_at: nowIso(),
      expires_at: expiresAt,
      max_devices: maxDevices,
      note: String(body.note || ''),
      customer: String(body.customer || ''),
      reseller: resellerName || '',
      reseller_id: resellerId || '',
      devices: [],
      sessions: [],
      activations: 0
    };
    db.keys.push(entry);
    created.push(keySummary(entry));
    logActivity('key_created', value, '', 'expires ' + expiresAt + ', ' + maxDevices + ' device(s)' + (resellerName ? ', reseller ' + resellerName : ''), req);
  }
  return { keys: created };
}

let db = emptyDb();

function loadDb() {
  try {
    if (fs.existsSync(DB_FILE)) {
      db = normalizeDb(JSON.parse(fs.readFileSync(DB_FILE, 'utf8')));
    }
  } catch (err) {
    console.error('[db] failed to read db.json, starting fresh:', err.message);
    db = emptyDb();
  }
  if (!db.settings.adminHash) {
    setAdminPassword(DEFAULT_ADMIN_PASSWORD, true);
  }
}

function saveDb() {
  try {
    const tmp = DB_FILE + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(db, null, 2), 'utf8');
    fs.renameSync(tmp, DB_FILE);
  } catch (err) {
    console.error('[db] save failed:', err.message);
  }
  scheduleGitHubBackup();
}

// Optional off-box backup: when GITHUB_BACKUP_TOKEN + GITHUB_BACKUP_REPO are
// set, db.json is committed to that repository (survives ephemeral hosts).
const GH_TOKEN = process.env.GITHUB_BACKUP_TOKEN || '';
const GH_REPO = process.env.GITHUB_BACKUP_REPO || ''; // "owner/repo"
const GH_PATH = process.env.GITHUB_BACKUP_PATH || 'mercy-dashboard-db.json';
const GH_BRANCH = process.env.GITHUB_BACKUP_BRANCH || 'main';
let ghTimer = null;
let ghBusy = false;

function scheduleGitHubBackup() {
  if (!GH_TOKEN || !GH_REPO) return;
  clearTimeout(ghTimer);
  ghTimer = setTimeout(() => { pushBackup().catch(() => {}); }, 1500);
}

async function ghApi(method, urlPath, body) {
  const res = await fetch('https://api.github.com' + urlPath, {
    method,
    headers: {
      Authorization: 'Bearer ' + GH_TOKEN,
      'User-Agent': 'mercy-dashboard',
      Accept: 'application/vnd.github+json',
      'Content-Type': 'application/json'
    },
    body: body ? JSON.stringify(body) : undefined
  });
  const text = await res.text();
  let json = null;
  try { json = text ? JSON.parse(text) : null; } catch (_) { json = null; }
  return { ok: res.ok, status: res.status, json };
}

async function pushBackup() {
  if (ghBusy) return;
  ghBusy = true;
  try {
    const content = Buffer.from(JSON.stringify(db, null, 2), 'utf8').toString('base64');
    const base = `/repos/${GH_REPO}/contents/${encodeURIComponent(GH_PATH).replace(/%2F/g, '/')}`;
    const existing = await ghApi('GET', `${base}?ref=${encodeURIComponent(GH_BRANCH)}`);
    const body = {
      message: 'Mercy dashboard backup ' + new Date().toISOString(),
      content,
      branch: GH_BRANCH
    };
    if (existing.ok && existing.json && existing.json.sha) body.sha = existing.json.sha;
    const put = await ghApi('PUT', base, body);
    if (!put.ok) console.error('[backup] github push failed:', put.status, JSON.stringify(put.json));
  } catch (err) {
    console.error('[backup] github push error:', err.message);
  } finally {
    ghBusy = false;
  }
}

async function pullBackupIfNeeded() {
  if (!GH_TOKEN || !GH_REPO) return;
  if (fs.existsSync(DB_FILE)) return;
  try {
    const url = `https://api.github.com/repos/${GH_REPO}/contents/${encodeURIComponent(GH_PATH).replace(/%2F/g, '/')}?ref=${encodeURIComponent(GH_BRANCH)}`;
    const res = await fetch(url, {
      headers: { Authorization: 'Bearer ' + GH_TOKEN, 'User-Agent': 'mercy-dashboard', Accept: 'application/vnd.github+json' }
    });
    if (!res.ok) return;
    const json = await res.json();
    const raw = Buffer.from(String(json.content || '').replace(/\n/g, ''), 'base64').toString('utf8');
    db = normalizeDb(JSON.parse(raw));
    fs.writeFileSync(DB_FILE, JSON.stringify(db, null, 2), 'utf8');
    console.log('[backup] restored db.json from GitHub');
  } catch (err) {
    console.error('[backup] restore failed:', err.message);
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function nowIso() { return new Date().toISOString(); }
function isoSeconds(date) { return new Date(date).toISOString().replace(/\.\d{3}Z$/, 'Z'); }
function sha256Hex(data) { return crypto.createHash('sha256').update(data).digest('hex'); }

function hmacSecret() {
  return process.env.LICENSE_HMAC_SECRET || db.settings.hmacSecret || DEFAULT_HMAC_SECRET;
}

function hmacSecretSource() {
  if (process.env.LICENSE_HMAC_SECRET) return 'env';
  if (db.settings.hmacSecret) return 'dashboard';
  return 'default';
}

function hashPassword(password, salt) {
  return crypto.scryptSync(String(password), salt, 32, { N: 16384, r: 8, p: 1 }).toString('hex');
}

function setAdminPassword(password, silent) {
  const salt = crypto.randomBytes(16).toString('hex');
  db.settings.adminSalt = salt;
  db.settings.adminHash = hashPassword(password, salt);
  if (!silent) saveDb();
}

function verifyAdminPassword(password) {
  if (!db.settings.adminSalt || !db.settings.adminHash) return false;
  const attempt = Buffer.from(hashPassword(password, db.settings.adminSalt), 'hex');
  const expected = Buffer.from(db.settings.adminHash, 'hex');
  return attempt.length === expected.length && crypto.timingSafeEqual(attempt, expected);
}

// Admin sessions live in memory (logging out / restart invalidates them).
const adminSessions = new Map();
const ADMIN_SESSION_TTL = 12 * 60 * 60 * 1000;

function createAdminSession() {
  const token = crypto.randomBytes(32).toString('hex');
  adminSessions.set(token, Date.now() + ADMIN_SESSION_TTL);
  return token;
}

function isAdmin(req) {
  const header = req.headers['authorization'] || '';
  const match = /^Bearer\s+([a-f0-9]{64})$/i.exec(header);
  if (!match) return false;
  const exp = adminSessions.get(match[1]);
  if (!exp) return false;
  if (Date.now() > exp) { adminSessions.delete(match[1]); return false; }
  return true;
}

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > limit) {
        reject(Object.assign(new Error('Payload too large'), { statusCode: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function readJson(req, limit = 64 * 1024) {
  const buf = await readBody(req, limit);
  if (!buf.length) return {};
  try {
    const parsed = JSON.parse(buf.toString('utf8'));
    return (parsed && typeof parsed === 'object') ? parsed : {};
  } catch (_) {
    throw Object.assign(new Error('Invalid JSON body'), { statusCode: 400 });
  }
}

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Content-Type, Authorization',
    'Access-Control-Allow-Methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS',
    'Content-Length': Buffer.byteLength(body)
  });
  res.end(body);
}

function dynamicPublicUrl() {
  try {
    const file = path.join(DATA_DIR, 'public_url.txt');
    if (fs.existsSync(file)) {
      const value = fs.readFileSync(file, 'utf8').trim();
      if (/^https?:\/\//i.test(value)) return value.replace(/\/+$/, '');
    }
  } catch (_) { /* ignore */ }
  return '';
}

function publicBase(req) {
  // The launcher rewrites public_url.txt whenever the tunnel URL changes.
  const live = dynamicPublicUrl();
  if (live) return live;
  if (process.env.PUBLIC_URL) return process.env.PUBLIC_URL.replace(/\/+$/, '');
  if (db.settings.publicUrl) return String(db.settings.publicUrl).replace(/\/+$/, '');
  const proto = String(req.headers['x-forwarded-proto'] || 'http').split(',')[0].trim();
  const host = String(req.headers['x-forwarded-host'] || req.headers['host'] || ('localhost:' + PORT)).split(',')[0].trim();
  return `${proto}://${host}`;
}

function clientIp(req) {
  return String(req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').split(',')[0].trim();
}

// ---------------------------------------------------------------------------
// License keys
// ---------------------------------------------------------------------------

function normalizeKey(value) {
  return String(value == null ? '' : value).trim().toUpperCase();
}

function randomGroup(len) {
  let out = '';
  for (let i = 0; i < len; i++) out += KEY_ALPHABET[crypto.randomInt(KEY_ALPHABET.length)];
  return out;
}

function generateKeyValue(prefix) {
  const p = String(prefix || 'MERCY').toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 10) || 'MERCY';
  return [p, randomGroup(4), randomGroup(4), randomGroup(4), randomGroup(4)].join('-');
}

function findKey(value) {
  const k = normalizeKey(value);
  if (!k) return null;
  return db.keys.find((entry) => entry.key === k) || null;
}

/** Same masking rule as the iOS app's MercyLicenseCrypto.maskLicenseKey. */
function maskLicenseKey(key) {
  const parts = String(key).split('-').filter((p) => p.length > 0);
  if (parts.length >= 2) {
    return parts
      .map((part, index) => (index === 0 || index === parts.length - 1 ? part : '•'.repeat(Array.from(part).length)))
      .join('-');
  }
  return key.length > 8 ? key.slice(0, 4) + '••••' + key.slice(-4) : key;
}

function effectiveStatus(entry, now = Date.now()) {
  if (entry.status === 'revoked') return 'revoked';
  if (entry.expires_at && Date.parse(entry.expires_at) < now) return 'expired';
  return 'active';
}

function signLicenseResponse(fields) {
  const canonical = [
    fields.product, fields.key, fields.maskedKey, fields.status, fields.expiresAt,
    fields.fingerprint, fields.sessionToken, fields.issuedAt, fields.nonce
  ].join('|');
  return crypto.createHmac('sha256', hmacSecret()).update(canonical, 'utf8').digest('hex');
}

function compareVersions(a, b) {
  const parse = (v) => String(v || '').split(/[^0-9]+/).filter(Boolean).map((n) => parseInt(n, 10) || 0);
  const pa = parse(a);
  const pb = parse(b);
  if (!pa.length) return 0;
  const count = Math.max(pa.length, pb.length);
  for (let i = 0; i < count; i++) {
    const x = pa[i] || 0;
    const y = pb[i] || 0;
    if (x !== y) return x > y ? 1 : -1;
  }
  return 0;
}

function updateForApp(appVersion, base) {
  const u = db.update || {};
  const none = { update_required: false, update_url: null, update_version: '', update_name: '' };
  if (!u.enabled) return none;
  const newer = compareVersions(u.version, appVersion) > 0;
  if (!newer) return none;
  let url = String(u.url || '').trim();
  if (!url && u.file) url = `${base}/updates/${encodeURIComponent(u.file)}`;
  if (!url) return none;
  return {
    update_required: !!u.required,
    update_url: url,
    update_version: String(u.version || ''),
    update_name: String(u.name || 'MRCY EXTERNAL Update')
  };
}

function logActivity(type, key, fingerprint, detail, req) {
  db.activity.unshift({
    time: nowIso(),
    type,
    key: key || '',
    fingerprint: fingerprint || '',
    detail: detail || '',
    ip: req ? clientIp(req) : ''
  });
  if (db.activity.length > MAX_ACTIVITY) db.activity.length = MAX_ACTIVITY;
}

function keySummary(entry) {
  const status = effectiveStatus(entry);
  return {
    key: entry.key,
    status,
    created_at: entry.created_at,
    expires_at: entry.expires_at,
    max_devices: entry.max_devices,
    devices: (entry.devices || []).map((d) => ({
      fingerprint: d.fingerprint,
      device_id: d.device_id || '',
      activated_at: d.activated_at,
      last_seen: d.last_seen || d.activated_at
    })),
    note: entry.note || '',
    customer: entry.customer || '',
    reseller: entry.reseller || '',
    activations: entry.activations || 0,
    last_verify_at: entry.last_verify_at || '',
    last_activated_at: entry.last_activated_at || ''
  };
}

function publicKeyView(entry) {
  return pickKey(entry, true);
}

function pickKey(entry) {
  return {
    key: entry.key,
    status: entry.status,
    created_at: entry.created_at,
    expires_at: entry.expires_at,
    max_devices: entry.max_devices,
    note: entry.note || '',
    customer: entry.customer || '',
    reseller: entry.reseller || '',
    devices: (entry.devices || []).map((d) => ({
      fingerprint: d.fingerprint,
      device_id: d.device_id || '',
      activated_at: d.activated_at,
      last_seen: d.last_seen || d.activated_at
    })),
    activations: entry.activations || 0,
    last_verify_at: entry.last_verify_at || '',
    last_activated_at: entry.last_activated_at || ''
  };
}

// ---------------------------------------------------------------------------
// Public license API (consumed by the iOS app)
// ---------------------------------------------------------------------------

function buildActivationResponse(entry, body, req, sessionToken) {
  const nonce = String(body.nonce || '');
  const fingerprint = String(body.device_fingerprint || '');
  const issuedAt = isoSeconds(Date.now());
  const expiresAt = isoSeconds(entry.expires_at || LIFETIME_EXPIRY);
  const maskedKey = maskLicenseKey(entry.key);
  const product = String(body.product_identifier || PRODUCT_ID);
  const signature = signLicenseResponse({
    product,
    key: entry.key,
    maskedKey,
    status: 'active',
    expiresAt,
    fingerprint,
    sessionToken,
    issuedAt,
    nonce
  });
  const upd = updateForApp(String(body.app_version || ''), publicBase(req));
  return {
    status: 'active',
    masked_key: maskedKey,
    expires_at: expiresAt,
    issued_at: issuedAt,
    session_token: sessionToken,
    nonce,
    signature,
    update_required: upd.update_required,
    update_url: upd.update_url,
    update_version: upd.update_version,
    update_name: upd.update_name
  };
}

function addDevice(entry, fingerprint, deviceId) {
  const now = nowIso();
  let device = (entry.devices || []).find((d) => d.fingerprint === fingerprint);
  if (!device) {
    device = { fingerprint, device_id: deviceId || '', activated_at: now, last_seen: now };
    entry.devices = entry.devices || [];
    entry.devices.push(device);
  } else {
    if (deviceId) device.device_id = deviceId;
    device.last_seen = now;
  }
  return device;
}

function addSession(entry, fingerprint) {
  const token = crypto.randomBytes(24).toString('hex');
  entry.sessions = entry.sessions || [];
  // Keep the session table small: max 8 live sessions per key.
  entry.sessions.push({ token, fingerprint, created_at: nowIso() });
  while (entry.sessions.length > 8) entry.sessions.shift();
  return token;
}

async function handleActivate(req, res) {
  const body = await readJson(req);
  const keyValue = normalizeKey(body.key);
  const fingerprint = String(body.device_fingerprint || '').trim();
  const nonce = String(body.nonce || '').trim();
  if (!keyValue || !fingerprint || !nonce) {
    return sendJson(res, 400, { code: 'invalid_request', message: 'Missing key, device fingerprint or nonce.' });
  }
  const entry = findKey(keyValue);
  if (!entry) {
    logActivity('activate_failed', keyValue, fingerprint, 'key not found', req);
    saveDb();
    return sendJson(res, 404, { code: 'invalid_key', message: 'License key not found.' });
  }
  if (entry.status === 'revoked') {
    logActivity('activate_failed', entry.key, fingerprint, 'revoked', req);
    saveDb();
    return sendJson(res, 403, { code: 'revoked', message: 'License key has been revoked.' });
  }
  if (entry.expires_at && Date.parse(entry.expires_at) < Date.now()) {
    logActivity('activate_failed', entry.key, fingerprint, 'expired', req);
    saveDb();
    return sendJson(res, 403, { code: 'expired', message: 'License key has expired.' });
  }
  entry.devices = entry.devices || [];
  const known = entry.devices.find((d) => d.fingerprint === fingerprint);
  const maxDevices = Math.max(1, parseInt(entry.max_devices || 1, 10));
  if (!known && entry.devices.length >= maxDevices) {
    logActivity('activate_failed', entry.key, fingerprint, 'device limit reached', req);
    saveDb();
    return sendJson(res, 403, { code: 'device_limit', message: 'Device limit reached for this license key.' });
  }
  addDevice(entry, fingerprint, String(body.device_id || ''));
  const token = addSession(entry, fingerprint);
  entry.activations = (entry.activations || 0) + 1;
  entry.last_activated_at = nowIso();
  logActivity('activate', entry.key, fingerprint, 'activated on device', req);
  const response = buildActivationResponse(entry, body, req, token);
  saveDb();
  return sendJson(res, 200, response);
}

async function handleVerify(req, res) {
  const body = await readJson(req);
  const keyValue = normalizeKey(body.key);
  const fingerprint = String(body.device_fingerprint || '').trim();
  const nonce = String(body.nonce || '').trim();
  const sessionToken = String(body.session_token || '').trim();
  if (!keyValue || !fingerprint || !nonce) {
    return sendJson(res, 400, { code: 'invalid_request', message: 'Missing key, device fingerprint or nonce.' });
  }
  const entry = findKey(keyValue);
  if (!entry) {
    return sendJson(res, 401, { code: 'invalid_key', message: 'License key not found.' });
  }
  if (entry.status === 'revoked') {
    logActivity('verify_failed', entry.key, fingerprint, 'revoked', req);
    saveDb();
    return sendJson(res, 403, { code: 'revoked', message: 'License key has been revoked.' });
  }
  if (entry.expires_at && Date.parse(entry.expires_at) < Date.now()) {
    logActivity('verify_failed', entry.key, fingerprint, 'expired', req);
    saveDb();
    return sendJson(res, 403, { code: 'expired', message: 'License key has expired.' });
  }
  const session = (entry.sessions || []).find((s) => s.token === sessionToken);
  if (!session || session.fingerprint !== fingerprint) {
    logActivity('verify_failed', entry.key, fingerprint, 'session not found', req);
    saveDb();
    return sendJson(res, 401, { code: 'session_invalid', message: 'License session is no longer valid. Please enter your key again.' });
  }
  const device = (entry.devices || []).find((d) => d.fingerprint === fingerprint);
  if (!device) {
    logActivity('verify_failed', entry.key, fingerprint, 'device not bound', req);
    saveDb();
    return sendJson(res, 401, { code: 'device_not_bound', message: 'This device is not activated for this license key.' });
  }
  device.last_seen = nowIso();
  entry.last_verify_at = nowIso();
  logActivity('verify', entry.key, fingerprint, 'verified', req);
  const response = buildActivationResponse(entry, body, req, sessionToken);
  saveDb();
  return sendJson(res, 200, response);
}

async function handleDeactivate(req, res) {
  const body = await readJson(req);
  const fingerprint = String(body.device_fingerprint || '').trim();
  const sessionToken = String(body.session_token || '').trim();
  for (const entry of db.keys) {
    const sessions = entry.sessions || [];
    const idx = sessions.findIndex((s) => s.token === sessionToken && (!fingerprint || s.fingerprint === fingerprint));
    if (idx >= 0) {
      sessions.splice(idx, 1);
      entry.devices = (entry.devices || []).filter((d) => d.fingerprint !== fingerprint);
      logActivity('deactivate', entry.key, fingerprint, 'device deactivated', req);
      saveDb();
      break;
    }
  }
  return sendJson(res, 200, { ok: true });
}

// ---------------------------------------------------------------------------
// Admin API
// ---------------------------------------------------------------------------

async function handleAdmin(req, res, url) {
  const pathname = url.pathname;

  if (pathname === '/api/admin/login' && req.method === 'POST') {
    const body = await readJson(req);
    if (!verifyAdminPassword(String(body.password || ''))) {
      return sendJson(res, 401, { error: 'Wrong password' });
    }
    return sendJson(res, 200, { token: createAdminSession() });
  }

  if (!isAdmin(req)) {
    return sendJson(res, 401, { error: 'Unauthorized' });
  }

  if (pathname === '/api/admin/logout' && req.method === 'POST') {
    const match = /^Bearer\s+([a-f0-9]{64})$/i.exec(req.headers['authorization'] || '');
    if (match) adminSessions.delete(match[1]);
    return sendJson(res, 200, { ok: true });
  }

  if (pathname === '/api/admin/overview' && req.method === 'GET') {
    const now = Date.now();
    const counts = { total: db.keys.length, active: 0, expired: 0, revoked: 0, devices: 0 };
    for (const k of db.keys) {
      counts[effectiveStatus(k, now)]++;
      counts.devices += (k.devices || []).length;
    }
    const dayAgo = now - 24 * 60 * 60 * 1000;
    const activates24h = db.activity.filter((a) => a.type === 'activate' && Date.parse(a.time) >= dayAgo).length;
    const verifies24h = db.activity.filter((a) => a.type === 'verify' && Date.parse(a.time) >= dayAgo).length;
    let filesTotal = 0;
    try { filesTotal = fs.readdirSync(FILES_DIR).length + fs.readdirSync(UPDATES_DIR).length; } catch (_) { filesTotal = 0; }
    return sendJson(res, 200, {
      counts,
      resellers: (db.resellers || []).length,
      files_total: filesTotal,
      activates24h,
      verifies24h,
      recent: db.activity.slice(0, 12),
      update: db.update,
      server: {
        public_url: publicBase(req),
        hmac_secret_masked: maskSecret(hmacSecret()),
        hmac_secret_source: hmacSecretSource(),
        github_backup: !!(GH_TOKEN && GH_REPO),
        time: nowIso()
      }
    });
  }

  if (pathname === '/api/admin/keys' && req.method === 'GET') {
    const statusFilter = url.searchParams.get('status') || '';
    const q = (url.searchParams.get('q') || '').trim().toLowerCase();
    let list = db.keys.map(keySummary);
    if (statusFilter) list = list.filter((k) => k.status === statusFilter);
    if (q) list = list.filter((k) => k.key.toLowerCase().includes(q)
      || (k.note || '').toLowerCase().includes(q)
      || (k.customer || '').toLowerCase().includes(q));
    list.sort((a, b) => String(b.created_at).localeCompare(String(a.created_at)));
    return sendJson(res, 200, { keys: list });
  }

  if (pathname === '/api/admin/keys' && req.method === 'POST') {
    const body = await readJson(req);
    let resellerName = '';
    let resellerId = '';
    if (body.reseller) {
      const rs = findReseller(String(body.reseller)) || (db.resellers || []).find((r) => r.name === String(body.reseller));
      if (rs) { resellerName = rs.name; resellerId = rs.id; rs.keys_generated = (rs.keys_generated || 0) + Math.max(1, parseInt(body.count || 1, 10) || 1); }
      else resellerName = String(body.reseller);
    }
    const result = addKeysFor(body, resellerName, resellerId, req);
    if (result.error) return sendJson(res, 400, { error: result.error });
    saveDb();
    return sendJson(res, 200, { keys: result.keys });
  }

  const keyMatch = /^\/api\/admin\/keys\/([^/]+)$/.exec(pathname);
  if (keyMatch) {
    const entry = findKey(decodeURIComponent(keyMatch[1]));
    if (!entry) return sendJson(res, 404, { error: 'Key not found' });

    if (req.method === 'GET') {
      return sendJson(res, 200, { key: keySummary(entry) });
    }

    if (req.method === 'PATCH') {
      const body = await readJson(req);
      if (typeof body.note === 'string') entry.note = body.note;
      if (typeof body.customer === 'string') entry.customer = body.customer;
      if (body.max_devices != null) entry.max_devices = Math.max(1, parseInt(body.max_devices, 10) || 1);
      if (body.status === 'active' || body.status === 'revoked') {
        entry.status = body.status;
        if (body.status === 'revoked') entry.sessions = [];
        logActivity(body.status === 'revoked' ? 'key_revoked' : 'key_restored', entry.key, '', '', req);
      }
      if (body.expires_at === 'lifetime' || body.duration_days === 0 || body.duration_days === '0' || body.duration_days === 'lifetime') {
        entry.expires_at = LIFETIME_EXPIRY;
      } else if (body.expires_at) {
        const t = Date.parse(body.expires_at);
        if (isNaN(t)) return sendJson(res, 400, { error: 'Invalid expiry date' });
        entry.expires_at = isoSeconds(t);
      } else if (body.duration_days) {
        const days = Math.max(1, parseInt(body.duration_days, 10) || 1);
        const base = entry.expires_at && Date.parse(entry.expires_at) > Date.now() ? Date.parse(entry.expires_at) : Date.now();
        entry.expires_at = isoSeconds(base + days * 24 * 60 * 60 * 1000);
      }
      if (body.reset_devices) {
        entry.devices = [];
        entry.sessions = [];
        logActivity('devices_reset', entry.key, '', 'all devices released', req);
      }
      if (body.reset_sessions) entry.sessions = [];
      saveDb();
      return sendJson(res, 200, { key: keySummary(entry) });
    }

    if (req.method === 'DELETE') {
      entry.status = 'revoked';
      entry.sessions = [];
      logActivity('key_revoked', entry.key, '', '', req);
      saveDb();
      return sendJson(res, 200, { key: keySummary(entry) });
    }
  }

  // ---- MRCY IPA MANAGEMENT: games & feature sections ----

  if (pathname === '/api/admin/games' && req.method === 'GET') {
    const games = Object.values(db.games).map((g) => ({
      id: g.id,
      title: g.title,
      subtitle: g.subtitle,
      category: g.category,
      bundle_id: g.bundle_id || '',
      sections: g.sections,
      counts: Object.fromEntries(SECTION_KEYS.map((k) => [k, (g.sections[k] || []).length]))
    }));
    return sendJson(res, 200, { games, section_defs: SECTION_DEFS });
  }

  const gameMatch = /^\/api\/admin\/games\/([^/]+)$/.exec(pathname);
  if (gameMatch && req.method === 'GET') {
    const game = findGame(decodeURIComponent(gameMatch[1]));
    if (!game) return sendJson(res, 404, { error: 'Game not found' });
    return sendJson(res, 200, { game, section_defs: SECTION_DEFS });
  }

  const featListMatch = /^\/api\/admin\/games\/([^/]+)\/sections\/([^/]+)\/features$/.exec(pathname);
  if (featListMatch && req.method === 'POST') {
    const game = findGame(decodeURIComponent(featListMatch[1]));
    const section = decodeURIComponent(featListMatch[2]);
    if (!game) return sendJson(res, 404, { error: 'Game not found' });
    if (!SECTION_KEYS.includes(section)) return sendJson(res, 400, { error: 'Unknown section' });
    const body = await readJson(req);
    const name = String(body.name || '').trim();
    if (!name) return sendJson(res, 400, { error: 'Feature name is required' });
    const feature = {
      id: newId('f'),
      name,
      description: String(body.description || '').trim(),
      version: String(body.version || '').trim(),
      tag: String(body.tag || '').trim(),
      url: String(body.url || '').trim(),
      file: '',
      enabled: body.enabled !== false,
      created_at: nowIso(),
      updated_at: nowIso()
    };
    game.sections[section].unshift(feature);
    const sectionLabel = (SECTION_DEFS.find((d) => d.key === section) || {}).label || section;
    logActivity('feature_added', '', '', `${game.title} / ${sectionLabel} / ${name}`, req);
    saveDb();
    return sendJson(res, 200, { feature, section, game_id: game.id });
  }

  const featItemMatch = /^\/api\/admin\/games\/([^/]+)\/sections\/([^/]+)\/features\/([^/]+)$/.exec(pathname);
  if (featItemMatch) {
    const game = findGame(decodeURIComponent(featItemMatch[1]));
    const section = decodeURIComponent(featItemMatch[2]);
    const fid = decodeURIComponent(featItemMatch[3]);
    if (!game) return sendJson(res, 404, { error: 'Game not found' });
    if (!SECTION_KEYS.includes(section)) return sendJson(res, 400, { error: 'Unknown section' });
    const list = game.sections[section];
    const index = list.findIndex((f) => f.id === fid);
    if (index < 0) return sendJson(res, 404, { error: 'Feature not found' });

    if (req.method === 'PATCH') {
      const body = await readJson(req);
      const feature = list[index];
      if (typeof body.name === 'string' && body.name.trim()) feature.name = body.name.trim();
      if (typeof body.description === 'string') feature.description = body.description.trim();
      if (typeof body.version === 'string') feature.version = body.version.trim();
      if (typeof body.tag === 'string') feature.tag = body.tag.trim();
      if (typeof body.url === 'string') {
        feature.url = body.url.trim();
        if (feature.url) feature.file = '';
      }
      if (typeof body.enabled === 'boolean') feature.enabled = body.enabled;
      feature.updated_at = nowIso();
      const sectionLabel = (SECTION_DEFS.find((d) => d.key === section) || {}).label || section;
      logActivity(body.enabled === false ? 'feature_disabled' : body.enabled === true ? 'feature_enabled' : 'feature_updated', '', '', `${game.title} / ${sectionLabel} / ${feature.name}`, req);
      saveDb();
      return sendJson(res, 200, { feature });
    }

    if (req.method === 'DELETE') {
      const removed = list.splice(index, 1)[0];
      const sectionLabel = (SECTION_DEFS.find((d) => d.key === section) || {}).label || section;
      logActivity('feature_removed', '', '', `${game.title} / ${sectionLabel} / ${removed.name}`, req);
      saveDb();
      return sendJson(res, 200, { ok: true, removed_id: fid });
    }
  }

  const featFileMatch = /^\/api\/admin\/games\/([^/]+)\/sections\/([^/]+)\/features\/([^/]+)\/file$/.exec(pathname);
  if (featFileMatch && req.method === 'POST') {
    const game = findGame(decodeURIComponent(featFileMatch[1]));
    const section = decodeURIComponent(featFileMatch[2]);
    const fid = decodeURIComponent(featFileMatch[3]);
    if (!game) return sendJson(res, 404, { error: 'Game not found' });
    if (!SECTION_KEYS.includes(section)) return sendJson(res, 400, { error: 'Unknown section' });
    const feature = (game.sections[section] || []).find((f) => f.id === fid);
    if (!feature) return sendJson(res, 404, { error: 'Feature not found' });
    const rawName = String(url.searchParams.get('filename') || 'feature.bin');
    const safe = rawName.replace(/[^A-Za-z0-9._-]/g, '_').slice(-80) || 'feature.bin';
    const target = path.join(FILES_DIR, safe);
    const maxBytes = 400 * 1024 * 1024;
    await new Promise((resolve, reject) => {
      const out = fs.createWriteStream(target + '.part');
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxBytes) {
          req.destroy();
          out.destroy();
          reject(Object.assign(new Error('File too large'), { statusCode: 413 }));
          return;
        }
        out.write(chunk);
      });
      req.on('end', () => out.end(() => {
        try { fs.renameSync(target + '.part', target); resolve(); } catch (err) { reject(err); }
      }));
      req.on('error', reject);
      out.on('error', reject);
    });
    feature.file = safe;
    feature.url = '';
    feature.updated_at = nowIso();
    const sectionLabel = (SECTION_DEFS.find((d) => d.key === section) || {}).label || section;
    logActivity('feature_file_uploaded', '', '', `${game.title} / ${sectionLabel} / ${feature.name} -> ${safe}`, req);
    saveDb();
    return sendJson(res, 200, {
      feature,
      file: safe,
      size: fs.statSync(target).size,
      url: `${publicBase(req)}/files/${encodeURIComponent(safe)}`
    });
  }

  // ---- RESELLER MANAGEMENT ----

  if (pathname === '/api/admin/resellers' && req.method === 'GET') {
    const list = (db.resellers || []).map((r) => {
      const keys = db.keys.filter((k) => k.reseller_id === r.id || (k.reseller && k.reseller === r.name));
      return {
        id: r.id,
        name: r.name,
        contact: r.contact || '',
        access_code: r.access_code,
        credits: r.credits || 0,
        status: r.status || 'active',
        note: r.note || '',
        created_at: r.created_at,
        keys_total: keys.length,
        keys_active: keys.filter((k) => effectiveStatus(k) === 'active').length
      };
    });
    return sendJson(res, 200, { resellers: list });
  }

  if (pathname === '/api/admin/resellers' && req.method === 'POST') {
    const body = await readJson(req);
    const name = String(body.name || '').trim();
    if (!name) return sendJson(res, 400, { error: 'Reseller name is required' });
    let code = 'RSLR-' + randomGroup(4) + '-' + randomGroup(4);
    while (findResellerByCode(code)) code = 'RSLR-' + randomGroup(4) + '-' + randomGroup(4);
    const reseller = {
      id: newId('rs'),
      name,
      contact: String(body.contact || '').trim(),
      access_code: code,
      credits: Math.max(0, parseInt(body.credits || 0, 10) || 0),
      status: 'active',
      note: String(body.note || '').trim(),
      keys_generated: 0,
      created_at: nowIso()
    };
    db.resellers.push(reseller);
    logActivity('reseller_added', '', '', name + ' (' + code + ')', req);
    saveDb();
    return sendJson(res, 200, { reseller });
  }

  const resellerMatch = /^\/api\/admin\/resellers\/([^/]+)$/.exec(pathname);
  if (resellerMatch) {
    const reseller = findReseller(decodeURIComponent(resellerMatch[1]));
    if (!reseller) return sendJson(res, 404, { error: 'Reseller not found' });

    if (req.method === 'GET') {
      const keys = db.keys.filter((k) => k.reseller_id === reseller.id || (k.reseller && k.reseller === reseller.name)).map(keySummary);
      return sendJson(res, 200, { reseller, keys });
    }
    if (req.method === 'PATCH') {
      const body = await readJson(req);
      if (typeof body.name === 'string' && body.name.trim()) reseller.name = body.name.trim();
      if (typeof body.contact === 'string') reseller.contact = body.contact.trim();
      if (typeof body.note === 'string') reseller.note = body.note.trim();
      if (body.status === 'active' || body.status === 'suspended') reseller.status = body.status;
      if (body.credits != null) reseller.credits = Math.max(0, parseInt(body.credits, 10) || 0);
      if (body.add_credits != null) reseller.credits = Math.max(0, (reseller.credits || 0) + (parseInt(body.add_credits, 10) || 0));
      if (body.reset_code) {
        let code = 'RSLR-' + randomGroup(4) + '-' + randomGroup(4);
        while (findResellerByCode(code)) code = 'RSLR-' + randomGroup(4) + '-' + randomGroup(4);
        reseller.access_code = code;
      }
      logActivity('reseller_updated', '', '', reseller.name, req);
      saveDb();
      return sendJson(res, 200, { reseller });
    }
    if (req.method === 'DELETE') {
      db.resellers = db.resellers.filter((r) => r.id !== reseller.id);
      logActivity('reseller_removed', '', '', reseller.name, req);
      saveDb();
      return sendJson(res, 200, { ok: true, removed_id: reseller.id });
    }
  }

  // ---- FILE MANAGEMENT ----

  function listStoredFiles() {
    const out = [];
    for (const [dir, kind] of [[FILES_DIR, 'file'], [UPDATES_DIR, 'update']]) {
      let names = [];
      try { names = fs.readdirSync(dir); } catch (_) { names = []; }
      for (const name of names) {
        if (name.startsWith('.') || name.endsWith('.part')) continue;
        try {
          const stat = fs.statSync(path.join(dir, name));
          if (!stat.isFile()) continue;
          out.push({
            name,
            kind,
            size: stat.size,
            updated_at: stat.mtime.toISOString(),
            url: `${publicBase(req)}/${kind === 'update' ? 'updates' : 'files'}/${encodeURIComponent(name)}`
          });
        } catch (_) { /* ignore */ }
      }
    }
    out.sort((a, b) => String(b.updated_at).localeCompare(String(a.updated_at)));
    return out;
  }

  if (pathname === '/api/admin/files' && req.method === 'GET') {
    return sendJson(res, 200, { files: listStoredFiles() });
  }

  if (pathname === '/api/admin/files/upload' && req.method === 'POST') {
    const rawName = String(url.searchParams.get('filename') || 'file.bin');
    const safe = rawName.replace(/[^A-Za-z0-9._-]/g, '_').slice(-80) || 'file.bin';
    const target = path.join(FILES_DIR, safe);
    const maxBytes = 400 * 1024 * 1024;
    await new Promise((resolve, reject) => {
      const out = fs.createWriteStream(target + '.part');
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxBytes) {
          req.destroy();
          out.destroy();
          reject(Object.assign(new Error('File too large'), { statusCode: 413 }));
          return;
        }
        out.write(chunk);
      });
      req.on('end', () => out.end(() => {
        try { fs.renameSync(target + '.part', target); resolve(); } catch (err) { reject(err); }
      }));
      req.on('error', reject);
      out.on('error', reject);
    });
    logActivity('file_uploaded', '', '', safe + ' (' + fs.statSync(target).size + ' bytes)', req);
    saveDb();
    return sendJson(res, 200, {
      file: { name: safe, kind: 'file', size: fs.statSync(target).size, updated_at: nowIso(), url: `${publicBase(req)}/files/${encodeURIComponent(safe)}` }
    });
  }

  const fileMatch = /^\/api\/admin\/files\/([^/]+)$/.exec(pathname);
  if (fileMatch && req.method === 'DELETE') {
    const safe = path.basename(decodeURIComponent(fileMatch[1]));
    const kind = url.searchParams.get('kind') === 'update' ? 'update' : 'file';
    const dir = kind === 'update' ? UPDATES_DIR : FILES_DIR;
    const target = path.join(dir, safe);
    if (!fs.existsSync(target)) return sendJson(res, 404, { error: 'File not found' });
    try { fs.unlinkSync(target); } catch (err) { return sendJson(res, 500, { error: 'Could not delete file: ' + err.message }); }
    logActivity('file_deleted', '', '', safe, req);
    saveDb();
    return sendJson(res, 200, { ok: true, removed: safe });
  }

  if (pathname === '/api/admin/activity' && req.method === 'GET') {
    const limit = Math.min(500, Math.max(1, parseInt(url.searchParams.get('limit') || '200', 10) || 200));
    const keyFilter = normalizeKey(url.searchParams.get('key') || '');
    let list = db.activity;
    if (keyFilter) list = list.filter((a) => a.key === keyFilter);
    return sendJson(res, 200, { activity: list.slice(0, limit) });
  }

  if (pathname === '/api/admin/update' && req.method === 'GET') {
    return sendJson(res, 200, {
      update: db.update,
      resolved_url: db.update.file && !db.update.url ? `${publicBase(req)}/updates/${encodeURIComponent(db.update.file)}` : db.update.url,
      now: nowIso()
    });
  }

  if (pathname === '/api/admin/update' && req.method === 'PUT') {
    const body = await readJson(req);
    const u = db.update;
    if (typeof body.enabled === 'boolean') u.enabled = body.enabled;
    if (typeof body.required === 'boolean') u.required = body.required;
    if (typeof body.version === 'string') u.version = body.version.trim();
    if (body.build != null) u.build = parseInt(body.build, 10) || 0;
    if (typeof body.name === 'string') u.name = body.name.trim();
    if (typeof body.message === 'string') u.message = body.message;
    if (typeof body.url === 'string') u.url = body.url.trim();
    if (body.clear_file) u.file = '';
    if (u.enabled && (!u.version || (!u.url && !u.file))) {
      return sendJson(res, 400, { error: 'Update needs a version and either a download URL or an uploaded file.' });
    }
    u.updated_at = nowIso();
    if (u.version || u.url || u.file) {
      u.history = Array.isArray(u.history) ? u.history : [];
      u.history.unshift({
        version: u.version,
        build: u.build,
        name: u.name || '',
        url: u.url || (u.file ? 'file:' + u.file : ''),
        file: u.file || '',
        required: !!u.required,
        enabled: !!u.enabled,
        saved_at: u.updated_at
      });
      if (u.history.length > 30) u.history.length = 30;
    }
    logActivity('update_changed', '', '', `enabled=${u.enabled} version=${u.version} required=${u.required}`, req);
    saveDb();
    return sendJson(res, 200, {
      update: u,
      resolved_url: u.file && !u.url ? `${publicBase(req)}/updates/${encodeURIComponent(u.file)}` : u.url
    });
  }

  if (pathname === '/api/admin/update/upload' && req.method === 'POST') {
    const rawName = String(url.searchParams.get('filename') || 'update.ipa');
    const safe = rawName.replace(/[^A-Za-z0-9._-]/g, '_').slice(-80) || 'update.ipa';
    const target = path.join(UPDATES_DIR, safe);
    const maxBytes = 400 * 1024 * 1024;
    await new Promise((resolve, reject) => {
      const out = fs.createWriteStream(target + '.part');
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxBytes) {
          req.destroy();
          out.destroy();
          reject(Object.assign(new Error('File too large'), { statusCode: 413 }));
          return;
        }
        out.write(chunk);
      });
      req.on('end', () => out.end(() => {
        try { fs.renameSync(target + '.part', target); resolve(); } catch (err) { reject(err); }
      }));
      req.on('error', reject);
      out.on('error', reject);
    });
    const entry = db.update;
    entry.file = safe;
    if (!entry.url) entry.url = '';
    entry.updated_at = nowIso();
    logActivity('update_uploaded', '', '', safe, req);
    saveDb();
    return sendJson(res, 200, {
      file: safe,
      size: fs.statSync(target).size,
      url: `${publicBase(req)}/updates/${encodeURIComponent(safe)}`
    });
  }

  if (pathname === '/api/admin/settings' && req.method === 'GET') {
    return sendJson(res, 200, {
      public_url: db.settings.publicUrl || '',
      effective_public_url: publicBase(req),
      hmac_secret: hmacSecret(),
      hmac_secret_source: hmacSecretSource(),
      hmac_secret_masked: maskSecret(hmacSecret()),
      default_hmac_secret: DEFAULT_HMAC_SECRET,
      github_backup: !!(GH_TOKEN && GH_REPO),
      github_backup_repo: GH_REPO || ''
    });
  }

  if (pathname === '/api/admin/settings' && req.method === 'POST') {
    const body = await readJson(req);
    if (typeof body.public_url === 'string') {
      db.settings.publicUrl = body.public_url.trim().replace(/\/+$/, '');
    }
    if (typeof body.hmac_secret === 'string' && body.hmac_secret.trim()) {
      if (process.env.LICENSE_HMAC_SECRET) {
        return sendJson(res, 400, { error: 'LICENSE_HMAC_SECRET env var is set; change it there.' });
      }
      db.settings.hmacSecret = body.hmac_secret.trim();
      logActivity('settings_changed', '', '', 'hmac secret updated', req);
    }
    saveDb();
    return sendJson(res, 200, {
      public_url: db.settings.publicUrl,
      effective_public_url: publicBase(req),
      hmac_secret_source: hmacSecretSource(),
      hmac_secret_masked: maskSecret(hmacSecret())
    });
  }

  if (pathname === '/api/admin/password' && req.method === 'POST') {
    const body = await readJson(req);
    if (!verifyAdminPassword(String(body.current || ''))) {
      return sendJson(res, 400, { error: 'Current password is wrong' });
    }
    const next = String(body.password || '');
    if (next.length < 6) return sendJson(res, 400, { error: 'New password must be at least 6 characters' });
    setAdminPassword(next, false);
    logActivity('password_changed', '', '', '', req);
    return sendJson(res, 200, { ok: true });
  }

  return sendJson(res, 404, { error: 'Not found' });
}

function maskSecret(secret) {
  const s = String(secret || '');
  if (s.length <= 8) return '••••••••';
  return s.slice(0, 4) + '••••••••' + s.slice(-4);
}

// ---------------------------------------------------------------------------
// Static files & updates
// ---------------------------------------------------------------------------

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon'
};

function serveStatic(req, res, baseDir, relPath) {
  const safeRel = path.normalize(relPath).replace(/^(\.\.[/\\])+/, '');
  const target = path.join(baseDir, safeRel);
  if (!target.startsWith(baseDir)) {
    res.writeHead(403); res.end('Forbidden'); return;
  }
  fs.stat(target, (err, stat) => {
    if (err || !stat.isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('Not found');
      return;
    }
    const ext = path.extname(target).toLowerCase();
    const type = MIME[ext] || 'application/octet-stream';
    const compressible = /^(text\/|application\/(javascript|json))/i.test(type);
    const acceptsGzip = String((req && req.headers && req.headers['accept-encoding']) || '').includes('gzip');
    if (compressible && acceptsGzip && stat.size > 1024) {
      fs.readFile(target, (readErr, body) => {
        if (readErr) { res.writeHead(500); res.end('Read error'); return; }
        const packed = zlib.gzipSync(body, { level: 6 });
        res.writeHead(200, {
          'Content-Type': type,
          'Cache-Control': 'no-cache',
          'Content-Encoding': 'gzip',
          'Vary': 'Accept-Encoding',
          'Content-Length': packed.length
        });
        res.end(packed);
      });
      return;
    }
    res.writeHead(200, {
      'Content-Type': type,
      'Cache-Control': 'no-cache',
      'Content-Length': stat.size
    });
    fs.createReadStream(target).pipe(res);
  });
}

function serveStoredFile(res, dir, name) {
  let decoded = name;
  try { decoded = decodeURIComponent(name); } catch (_) {}
  const safe = path.basename(decoded);
  const target = path.join(dir, safe);
  fs.stat(target, (err, stat) => {
    if (err || !stat.isFile()) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'File not found' }));
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Disposition': `attachment; filename="${safe.replace(/"/g, '')}"`,
      'Content-Length': stat.size,
      'Cache-Control': 'no-store',
      'Access-Control-Allow-Origin': '*'
    });
    fs.createReadStream(target).pipe(res);
  });
}

function featureDownloadUrl(req, feature) {
  if (feature.url) return feature.url;
  if (feature.file) return `${publicBase(req)}/files/${encodeURIComponent(feature.file)}`;
  return '';
}

function publicFeature(req, game, f) {
  const downloadUrl = featureDownloadUrl(req, f);
  const out = {
    id: f.id,
    name: f.name,
    description: f.description,
    version: f.version,
    tag: f.tag || '',
    enabled: f.enabled !== false,
    has_file: !!downloadUrl,
    updated_at: f.updated_at
  };
  if (downloadUrl) out.download_url = downloadUrl;
  return out;
}

// ---------------------------------------------------------------------------
// HTTP server
// ---------------------------------------------------------------------------

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
    const pathname = url.pathname;

    if (req.method === 'OPTIONS') {
      res.writeHead(204, {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Headers': 'Content-Type, Authorization',
        'Access-Control-Allow-Methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS'
      });
      res.end();
      return;
    }

    // Public reseller key generation
    if (pathname === '/api/reseller/keys' && req.method === 'POST') {
      const body = await readJson(req);
      const rs = findResellerByCode(body.access_code);
      if (!rs) return sendJson(res, 401, { error: 'Invalid reseller access code' });
      if ((rs.status || 'active') !== 'active') return sendJson(res, 403, { error: 'Reseller account is suspended' });
      const count = Math.min(200, Math.max(1, parseInt(body.count || 1, 10) || 1));
      if ((rs.credits || 0) < count) return sendJson(res, 402, { error: 'Not enough credits. Available: ' + (rs.credits || 0) });
      const result = addKeysFor(Object.assign({}, body, { count }), rs.name, rs.id, req);
      if (result.error) return sendJson(res, 400, { error: result.error });
      rs.credits = (rs.credits || 0) - count;
      rs.keys_generated = (rs.keys_generated || 0) + count;
      logActivity('reseller_keys', '', '', rs.name + ' generated ' + count + ' key(s)', req);
      saveDb();
      return sendJson(res, 200, { keys: result.keys, credits_left: rs.credits });
    }

    // Public license API
    if (pathname === '/api/v1/licenses/activate' && req.method === 'POST') return await handleActivate(req, res);
    if (pathname === '/api/v1/licenses/verify' && req.method === 'POST') return await handleVerify(req, res);
    if (pathname === '/api/v1/licenses/deactivate' && req.method === 'POST') return await handleDeactivate(req, res);
    if (pathname === '/api/v1/app/update' && req.method === 'GET') {
      const appVersion = url.searchParams.get('version') || '';
      return sendJson(res, 200, Object.assign({
        enabled: !!db.update.enabled,
        version: db.update.version,
        build: db.update.build,
        name: db.update.name,
        message: db.update.message
      }, updateForApp(appVersion, publicBase(req))));
    }
    if (pathname === '/api/v1/health' || pathname === '/health') {
      return sendJson(res, 200, { ok: true, service: 'mercy-dashboard', time: nowIso() });
    }
    if (pathname.startsWith('/updates/') && req.method === 'GET') {
      return serveStoredFile(res, UPDATES_DIR, pathname.slice('/updates/'.length));
    }
    if (pathname.startsWith('/files/') && req.method === 'GET') {
      return serveStoredFile(res, FILES_DIR, pathname.slice('/files/'.length));
    }

    // MRCY IPA MANAGEMENT public API
    if (pathname === '/api/v1/games' && req.method === 'GET') {
      const games = Object.values(db.games).map((g) => ({
        id: g.id,
        title: g.title,
        subtitle: g.subtitle,
        category: g.category,
        bundle_id: g.bundle_id || '',
        sections: SECTION_DEFS.map((def) => ({
          key: def.key,
          label: def.label,
          features: (g.sections[def.key] || []).map((f) => publicFeature(req, g, f))
        }))
      }));
      return sendJson(res, 200, { games });
    }
    if (pathname === '/api/public/v1/patch/options' && req.method === 'GET') {
      const category = url.searchParams.get('category') || '';
      const game = Object.values(db.games).find((g) => g.category === category);
      if (!game) return sendJson(res, 404, { error: 'Unknown category' });
      const options = [];
      for (const def of SECTION_DEFS) {
        for (const f of game.sections[def.key] || []) {
          if (!f.enabled) continue;
          const downloadUrl = featureDownloadUrl(req, f);
          const option = {
            id: `${game.id}_${def.key}_${f.id}`,
            name: f.name,
            title: f.name,
            description: f.description,
            version: f.version,
            tag: f.tag || '',
            section: def.key,
            section_label: def.label,
            category: game.category,
            bundle_id: game.bundle_id || '',
            available: true,
            has_file: !!downloadUrl
          };
          if (downloadUrl) option.download_url = downloadUrl;
          options.push(option);
        }
      }
      return sendJson(res, 200, {
        category: game.category,
        game: game.title,
        bundle_id: game.bundle_id || '',
        updated_at: nowIso(),
        options,
        categories: [{ category: game.category, options }]
      });
    }

    // Admin API
    if (pathname.startsWith('/api/admin/')) {
      return await handleAdmin(req, res, url);
    }

    // Static dashboard UI
    if (req.method === 'GET' && (pathname === '/' || pathname === '/index.html')) {
      return serveStatic(req, res, PUBLIC_DIR, 'index.html');
    }
    if (req.method === 'GET' && pathname !== '/') {
      return serveStatic(req, res, PUBLIC_DIR, pathname.slice(1));
    }

    sendJson(res, 404, { error: 'Not found' });
  } catch (err) {
    const status = err && err.statusCode ? err.statusCode : 500;
    if (status >= 500) console.error('[server] error:', err);
    if (!res.headersSent) {
      sendJson(res, status, { code: 'server_error', message: status >= 500 ? 'Internal server error.' : err.message });
    } else {
      res.end();
    }
  }
});

(async () => {
  await pullBackupIfNeeded();
  loadDb();
  saveDb();
  server.listen(PORT, HOST, () => {
    console.log('MRCY External Dashboard listening on http://localhost:' + PORT);
    console.log('Default admin password: ' + (process.env.ADMIN_PASSWORD ? '(from ADMIN_PASSWORD env)' : DEFAULT_ADMIN_PASSWORD));
    console.log('HMAC secret source: ' + hmacSecretSource() + (hmacSecretSource() === 'default' ? ' (default placeholder — keep in sync with the app!)' : ''));
  });
})();
