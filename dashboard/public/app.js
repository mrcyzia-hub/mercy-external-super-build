/* MRCY IPA MANAGEMENT — admin dashboard frontend (vanilla JS, no dependencies) */
(function () {
  'use strict';

  const TOKEN_KEY = 'mercy_dash_token';
  let token = localStorage.getItem(TOKEN_KEY) || '';
  let currentKeys = [];
  let editingKey = null;

  // Games state
  let gamesData = [];          // [{id,title,subtitle,category,sections,counts}]
  let sectionDefs = [];        // [{key,label}]
  let currentGame = null;      // full game object with sections
  let currentSection = 'mdrag';
  let editingFeature = null;   // {gameId, section, id}

  const $ = (sel, root) => (root || document).querySelector(sel);
  const $$ = (sel, root) => Array.from((root || document).querySelectorAll(sel));
  const GAME_ICON = { free_fire_normal: 'FF', free_fire_max: 'FF MAX' };

  function esc(value) {
    return String(value == null ? '' : value)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function fmtDate(value) {
    if (!value) return '—';
    const d = new Date(value);
    if (isNaN(d.getTime())) return esc(value);
    const pad = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  function timeAgo(value) {
    if (!value) return '—';
    const diff = Date.now() - Date.parse(value);
    if (isNaN(diff)) return '—';
    const s = Math.floor(diff / 1000);
    if (s < 60) return `${Math.max(0, s)}s ago`;
    const m = Math.floor(s / 60);
    if (m < 60) return `${m}m ago`;
    const h = Math.floor(m / 60);
    if (h < 24) return `${h}h ago`;
    const d = Math.floor(h / 24);
    return `${d}d ago`;
  }

  function toast(message, isError) {
    const el = $('#toast');
    el.textContent = message;
    el.className = 'toast' + (isError ? ' err' : '');
    clearTimeout(toast._t);
    toast._t = setTimeout(() => el.classList.add('hidden'), 2600);
  }

  async function api(path, options) {
    const opts = Object.assign({}, options || {});
    opts.headers = Object.assign({ 'Content-Type': 'application/json' }, opts.headers || {});
    if (token) opts.headers.Authorization = 'Bearer ' + token;
    let res;
    try {
      res = await fetch(path, opts);
    } catch (_) {
      throw new Error('Connection lost — this tab is using an old dashboard URL. Open the current URL shown in the launcher window and try again.');
    }
    let data = null;
    const text = await res.text();
    try { data = text ? JSON.parse(text) : null; } catch (_) { data = null; }
    if (res.status === 401 && path !== '/api/admin/login') {
      doLogout(true);
      throw new Error('Session expired. Please sign in again.');
    }
    if (!res.ok) {
      throw new Error((data && (data.error || data.message)) || `Request failed (HTTP ${res.status})`);
    }
    return data;
  }

  function uploadFile(url, file, onProgress) {
    return new Promise((resolve, reject) => {
      const xhr = new XMLHttpRequest();
      xhr.open('POST', url);
      xhr.setRequestHeader('Authorization', 'Bearer ' + token);
      xhr.upload.onprogress = (ev) => {
        if (ev.lengthComputable && onProgress) onProgress(Math.round((ev.loaded / ev.total) * 100));
      };
      xhr.onload = () => {
        if (xhr.status >= 200 && xhr.status < 300) {
          try { resolve(JSON.parse(xhr.responseText)); } catch (_) { resolve({}); }
        } else {
          reject(new Error('Upload failed (HTTP ' + xhr.status + ')'));
        }
      };
      xhr.onerror = () => reject(new Error('Upload failed (network error)'));
      xhr.send(file);
    });
  }

  // ------------------------------------------------------------------ auth

  function showLogin() {
    $('#loginView').classList.remove('hidden');
    $('#appView').classList.add('hidden');
  }

  function showApp() {
    $('#loginView').classList.add('hidden');
    $('#appView').classList.remove('hidden');
  }

  function doLogout(silent) {
    if (!silent && token) {
      fetch('/api/admin/logout', { method: 'POST', headers: { Authorization: 'Bearer ' + token } }).catch(() => {});
    }
    token = '';
    localStorage.removeItem(TOKEN_KEY);
    showLogin();
  }

  $('#loginForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    $('#loginError').textContent = '';
    try {
      const res = await fetch('/api/admin/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ password: $('#loginPassword').value })
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(data.error || 'Login failed');
      token = data.token;
      localStorage.setItem(TOKEN_KEY, token);
      $('#loginPassword').value = '';
      showApp();
      await refreshAll();
    } catch (err) {
      $('#loginError').textContent = err.message;
    }
  });

  $('#logoutBtn').addEventListener('click', () => doLogout(false));

  // ------------------------------------------------------------------ navigation

  let currentView = 'home';

  const TOOL_VIEWS = {
    keys: { load: loadKeys },
    resellers: { load: loadResellers },
    files: { load: loadFiles },
    update: { load: loadUpdate },
    activity: { load: loadActivity },
    settings: { load: loadSettings }
  };

  function closeDrawer() {
    $('#drawer').classList.add('hidden');
    $('#drawerOverlay').classList.add('hidden');
  }

  function openDrawer() {
    $('#drawer').classList.remove('hidden');
    $('#drawerOverlay').classList.remove('hidden');
  }

  function setDrawerActive(nav) {
    $$('#drawer .drawer-link').forEach((b) => b.classList.toggle('active', b.dataset.nav === nav));
  }

  function navigate(view) {
    closeDrawer();
    currentView = view;
    const tool = Object.prototype.hasOwnProperty.call(TOOL_VIEWS, view);
    $$('.panel').forEach((p) => p.classList.toggle('active', tool ? p.id === 'tab-' + view : p.id === 'tab-games'));
    if (view === 'home') {
      currentGame = null;
      $('#gameManager').classList.add('hidden');
      $('#gamesHome').classList.remove('hidden');
      setDrawerActive('home');
      loadGames();
    } else if (view.indexOf('game:') === 0) {
      setDrawerActive(view);
      openGame(view.slice(5));
    } else if (tool) {
      setDrawerActive(view);
      TOOL_VIEWS[view].load();
    }
    window.scrollTo({ top: 0, behavior: 'smooth' });
  }

  $('#menuBtn').addEventListener('click', openDrawer);
  $('#drawerClose').addEventListener('click', closeDrawer);
  $('#drawerOverlay').addEventListener('click', closeDrawer);
  $$('#drawer .drawer-link').forEach((btn) => btn.addEventListener('click', () => navigate(btn.dataset.nav)));

  async function refreshAll() {
    try {
      const overview = await api('/api/admin/overview');
      $('#serverUrlPill').textContent = overview.server.public_url;
    } catch (_) {}
    if (currentView === 'home' || currentView.indexOf('game:') === 0) {
      await loadGames();
    } else if (TOOL_VIEWS[currentView]) {
      TOOL_VIEWS[currentView].load();
    }
  }

  // ------------------------------------------------------------------ GAMES

  async function loadGames() {
    try {
      const data = await api('/api/admin/games');
      gamesData = data.games || [];
      sectionDefs = data.section_defs || [];
      if (currentGame) {
        const fresh = gamesData.find((g) => g.id === currentGame.id);
        if (fresh) currentGame = fresh;
      }
      renderGameCards();
      if (currentGame) {
        $('#gamesHome').classList.add('hidden');
        $('#gameManager').classList.remove('hidden');
        renderGameManager();
      } else {
        $('#gameManager').classList.add('hidden');
        $('#gamesHome').classList.remove('hidden');
      }
    } catch (err) {
      toast(err.message, true);
    }
  }

  function renderGameCards() {
    const host = $('#gameCards');
    host.innerHTML = gamesData.map((g) => {
      const total = sectionDefs.reduce((n, def) => n + ((g.sections[def.key] || []).length), 0);
      const enabled = sectionDefs.reduce((n, def) => n + (g.sections[def.key] || []).filter((f) => f.enabled !== false).length, 0);
      const chips = sectionDefs.map((def) => {
        const count = (g.sections[def.key] || []).length;
        return `<span class="chip ${count ? '' : 'zero'}">${esc(def.label)} <b>${count}</b></span>`;
      }).join('');
      return `
        <button type="button" class="game-card" data-game="${esc(g.id)}">
          <div class="game-card-head">
            <span class="game-icon">${esc(GAME_ICON[g.id] || g.title.slice(0, 2).toUpperCase())}</span>
            <div>
              <div class="game-name">${esc(g.title)}</div>
              <div class="game-sub">${esc(g.subtitle || '')}</div>
            </div>
          </div>
          <div class="game-chips">${chips}</div>
          <div class="game-card-foot">
            <span class="game-total">${enabled} active · ${total} total features</span>
            <span class="game-open">Open Feature Manager →</span>
          </div>
        </button>`;
    }).join('');
    $$('#gameCards .game-card').forEach((card) => card.addEventListener('click', () => navigate('game:' + card.dataset.game)));
  }

  async function openGame(gameId) {
    try {
      const data = await api('/api/admin/games/' + encodeURIComponent(gameId));
      currentGame = data.game;
      sectionDefs = data.section_defs || sectionDefs;
      currentSection = sectionDefs.length ? sectionDefs[0].key : 'mdrag';
      $('#gamesHome').classList.add('hidden');
      $('#gameManager').classList.remove('hidden');
      $('#featureForm').classList.add('hidden');
      renderGameManager();
      window.scrollTo({ top: 0, behavior: 'smooth' });
    } catch (err) {
      toast(err.message, true);
    }
  }

  function showGamesHome() {
    navigate('home');
  }

  $('#backToGames').addEventListener('click', showGamesHome);

  function renderGameManager() {
    if (!currentGame) return;
    const game = currentGame;
    $('#gmTitle').textContent = game.title;
    $('#gmSubtitle').textContent = game.subtitle || '';
    $('#gmCategory').textContent = game.category;
    $('#gmIcon').textContent = GAME_ICON[game.id] || game.title.slice(0, 2).toUpperCase();
    $('#gmIcon').style.background = game.id === 'free_fire_max'
      ? 'linear-gradient(145deg, #6aa9ff, #3f7dff 55%, #1a3fb8)'
      : 'linear-gradient(145deg, #ff66ad, #ff2d87 55%, #b3175f)';

    const total = sectionDefs.reduce((n, def) => n + ((game.sections[def.key] || []).length), 0);
    const enabled = sectionDefs.reduce((n, def) => n + (game.sections[def.key] || []).filter((f) => f.enabled !== false).length, 0);
    $('#gmStat').textContent = `${enabled} active / ${total} total`;

    $('#sectionTabs').innerHTML = sectionDefs.map((def) => {
      const count = (game.sections[def.key] || []).length;
      return `<button type="button" class="section-tab ${def.key === currentSection ? 'active' : ''}" data-section="${esc(def.key)}">
        ${esc(def.label)} <span class="cnt">${count}</span>
      </button>`;
    }).join('');
    $$('#sectionTabs .section-tab').forEach((btn) => btn.addEventListener('click', () => {
      currentSection = btn.dataset.section;
      $('#featureForm').classList.add('hidden');
      renderGameManager();
    }));

    renderFeatureList();
  }

  function renderFeatureList() {
    const game = currentGame;
    if (!game) return;
    const def = sectionDefs.find((d) => d.key === currentSection) || { key: currentSection, label: currentSection.toUpperCase() };
    const list = game.sections[currentSection] || [];
    $('#sectionTitle').textContent = def.label;
    $('#sectionCount').textContent = `· ${list.length} feature${list.length === 1 ? '' : 's'}`;

    const host = $('#featureList');
    if (!list.length) {
      host.innerHTML = `<div class="empty-state"><b>No features in ${esc(def.label)} yet</b>
        Click <b style="display:inline">+ Add Feature</b> to create the first feature for ${esc(game.title)}.</div>`;
      return;
    }
    host.innerHTML = list.map((f) => {
      const download = f.url || (f.file ? location.origin + '/files/' + encodeURIComponent(f.file) : '');
      const fileChip = f.url
        ? `<a class="file-chip" href="${esc(f.url)}" target="_blank" rel="noopener">🔗 ${esc(f.url)}</a>`
        : (f.file ? `<a class="file-chip" href="/files/${encodeURIComponent(f.file)}" target="_blank" rel="noopener">📦 ${esc(f.file)}</a>` : `<span class="file-chip muted">no file attached</span>`);
      return `
        <div class="feature-item ${f.enabled === false ? 'off' : ''}" data-id="${esc(f.id)}">
          <div class="feature-bullet">${esc((f.name || '?').trim().charAt(0).toUpperCase())}</div>
          <div class="feature-main">
            <div class="feature-title-row">
              <span class="feature-name">${esc(f.name)}</span>
              ${f.version ? `<span class="badge cyan">v${esc(f.version)}</span>` : ''}
              ${f.tag ? `<span class="badge neutral">${esc(f.tag)}</span>` : ''}
              <span class="badge ${f.enabled === false ? 'neutral' : 'active'}">${f.enabled === false ? 'Disabled' : 'Enabled'}</span>
            </div>
            ${f.description ? `<div class="feature-desc">${esc(f.description)}</div>` : ''}
            <div class="feature-meta">
              ${fileChip}
              <span>Updated ${timeAgo(f.updated_at)}</span>
            </div>
          </div>
          <div class="feature-side">
            <label class="switch" title="Enable / disable feature">
              <input type="checkbox" data-toggle="${esc(f.id)}" ${f.enabled === false ? '' : 'checked'}>
              <span class="track"></span>
            </label>
            <div class="feature-actions">
              <button type="button" class="btn small" data-edit-feature="${esc(f.id)}">Edit</button>
              <button type="button" class="btn small danger" data-delete-feature="${esc(f.id)}">Delete</button>
            </div>
          </div>
        </div>`;
    }).join('');

    $$('#featureList [data-toggle]').forEach((input) => input.addEventListener('change', async () => {
      try {
        await api(`/api/admin/games/${encodeURIComponent(game.id)}/sections/${encodeURIComponent(currentSection)}/features/${encodeURIComponent(input.dataset.toggle)}`, {
          method: 'PATCH', body: JSON.stringify({ enabled: input.checked })
        });
        toast(input.checked ? 'Feature enabled' : 'Feature disabled');
        await reloadCurrentGame();
      } catch (err) { toast(err.message, true); await reloadCurrentGame(); }
    }));

    $$('#featureList [data-edit-feature]').forEach((btn) => btn.addEventListener('click', () => openFeatureModal(btn.dataset.editFeature)));
    $$('#featureList [data-delete-feature]').forEach((btn) => btn.addEventListener('click', async () => {
      const f = (game.sections[currentSection] || []).find((x) => x.id === btn.dataset.deleteFeature);
      if (!confirm(`Delete feature "${f ? f.name : ''}" from ${game.title}? This cannot be undone.`)) return;
      try {
        await api(`/api/admin/games/${encodeURIComponent(game.id)}/sections/${encodeURIComponent(currentSection)}/features/${encodeURIComponent(btn.dataset.deleteFeature)}`, { method: 'DELETE' });
        toast('Feature deleted');
        await reloadCurrentGame();
      } catch (err) { toast(err.message, true); }
    }));
  }

  async function reloadCurrentGame() {
    if (!currentGame) return;
    try {
      const data = await api('/api/admin/games/' + encodeURIComponent(currentGame.id));
      currentGame = data.game;
      renderGameManager();
    } catch (err) { toast(err.message, true); }
  }

  // Add feature form
  $('#addFeatureBtn').addEventListener('click', () => {
    const form = $('#featureForm');
    form.classList.toggle('hidden');
    if (!form.classList.contains('hidden')) {
      form.reset();
      $('#featureUploadStatus').textContent = '';
      const nameInput = form.querySelector('input[name="name"]');
      if (nameInput) nameInput.focus();
    }
  });
  $('#featureCancelBtn').addEventListener('click', () => {
    $('#featureForm').classList.add('hidden');
  });

  $('#featureForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!currentGame) return;
    const form = e.target;
    const name = form.querySelector('input[name="name"]').value.trim();
    if (!name) { toast('Feature name is required', true); return; }
    const saveBtn = $('#featureSaveBtn');
    saveBtn.disabled = true;
    try {
      const created = await api(`/api/admin/games/${encodeURIComponent(currentGame.id)}/sections/${encodeURIComponent(currentSection)}/features`, {
        method: 'POST',
        body: JSON.stringify({
          name,
          version: form.querySelector('input[name="version"]').value.trim(),
          tag: form.querySelector('input[name="tag"]').value.trim(),
          description: form.querySelector('input[name="description"]').value.trim(),
          url: form.querySelector('input[name="url"]').value.trim()
        })
      });
      const fileInput = form.querySelector('input[name="file"]');
      if (fileInput.files && fileInput.files[0]) {
        const status = $('#featureUploadStatus');
        status.textContent = 'Uploading file… 0%';
        await uploadFile(
          `/api/admin/games/${encodeURIComponent(currentGame.id)}/sections/${encodeURIComponent(currentSection)}/features/${encodeURIComponent(created.feature.id)}/file?filename=${encodeURIComponent(fileInput.files[0].name)}`,
          fileInput.files[0],
          (p) => { status.textContent = 'Uploading file… ' + p + '%'; }
        );
      }
      form.reset();
      form.classList.add('hidden');
      toast('Feature added');
      await reloadCurrentGame();
    } catch (err) {
      toast(err.message, true);
    } finally {
      saveBtn.disabled = false;
    }
  });

  // Edit feature modal
  function openFeatureModal(featureId) {
    if (!currentGame) return;
    const f = (currentGame.sections[currentSection] || []).find((x) => x.id === featureId);
    if (!f) return;
    editingFeature = { gameId: currentGame.id, section: currentSection, id: f.id };
    $('#featEditId').textContent = f.id;
    $('#featEditName').value = f.name || '';
    $('#featEditVersion').value = f.version || '';
    $('#featEditDescription').value = f.description || '';
    $('#featEditTag').value = f.tag || '';
    $('#featEditUrl').value = f.url || '';
    $('#featEditEnabled').checked = f.enabled !== false;
    $('#featEditFile').value = '';
    $('#featureModal').classList.remove('hidden');
  }

  $('#featureModalClose').addEventListener('click', () => $('#featureModal').classList.add('hidden'));

  $('#featureEditForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!editingFeature) return;
    const { gameId, section, id } = editingFeature;
    try {
      await api(`/api/admin/games/${encodeURIComponent(gameId)}/sections/${encodeURIComponent(section)}/features/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: JSON.stringify({
          name: $('#featEditName').value.trim(),
          version: $('#featEditVersion').value.trim(),
          description: $('#featEditDescription').value.trim(),
          tag: $('#featEditTag').value.trim(),
          url: $('#featEditUrl').value.trim(),
          enabled: $('#featEditEnabled').checked
        })
      });
      const fileInput = $('#featEditFile');
      if (fileInput.files && fileInput.files[0]) {
        await uploadFile(
          `/api/admin/games/${encodeURIComponent(gameId)}/sections/${encodeURIComponent(section)}/features/${encodeURIComponent(id)}/file?filename=${encodeURIComponent(fileInput.files[0].name)}`,
          fileInput.files[0]
        );
      }
      $('#featureModal').classList.add('hidden');
      toast('Feature updated');
      if (currentGame && currentGame.id === gameId) await reloadCurrentGame();
    } catch (err) {
      toast(err.message, true);
    }
  });

  // ------------------------------------------------------------------ keys

  function statusBadge(status) {
    return `<span class="badge ${esc(status)}">${esc(status)}</span>`;
  }

  function deviceCell(entry) {
    const used = entry.devices.length;
    const max = entry.max_devices;
    if (!used) return `<span class="muted">0 / ${esc(max)}</span>`;
    const rows = entry.devices.map((d) =>
      `<div class="device-row">• <code>${esc(String(d.fingerprint).slice(0, 16))}…</code> last ${timeAgo(d.last_seen)}<br><span class="muted">id: ${esc(d.device_id || '—')}</span></div>`
    ).join('');
    return `<span class="devices-toggle" data-toggle-devices="${esc(entry.key)}">${used} / ${esc(max)}</span>
      <div class="device-list hidden" id="dev-${esc(entry.key)}">${rows}</div>`;
  }

  async function loadKeys() {
    try {
      const q = encodeURIComponent($('#keySearch').value.trim());
      const st = encodeURIComponent($('#keyStatusFilter').value);
      const data = await api(`/api/admin/keys?q=${q}&status=${st}`);
      currentKeys = data.keys || [];
      $('#keyCount').textContent = `(${currentKeys.length})`;
      const body = $('#keysBody');
      if (!currentKeys.length) {
        body.innerHTML = '<tr><td colspan="8" class="empty">No keys match. Generate one above.</td></tr>';
        return;
      }
      body.innerHTML = currentKeys.map((k) => `
        <tr>
          <td>
            <code class="key">${esc(k.key)}</code>
            <div><button class="btn ghost small" data-copy="${esc(k.key)}">Copy</button></div>
          </td>
          <td>${statusBadge(k.status)}</td>
          <td>
            ${k.customer ? `<b>${esc(k.customer)}</b><br>` : ''}
            <span class="muted">${esc(k.note || '—')}</span>
          </td>
          <td>${k.reseller ? `<span class="badge pink">${esc(k.reseller)}</span>` : '<span class="muted">—</span>'}</td>
          <td>${deviceCell(k)}</td>
          <td>${fmtDate(k.expires_at)}</td>
          <td>${k.last_verify_at ? timeAgo(k.last_verify_at) : '—'}</td>
          <td>
            <div class="actions">
              <button class="btn small" data-edit="${esc(k.key)}">Edit</button>
              <button class="btn small" data-copy="${esc(k.key)}">Copy</button>
              <button class="btn small" data-reset="${esc(k.key)}">Reset devices</button>
              ${k.status === 'revoked'
                ? `<button class="btn small ok" data-restore="${esc(k.key)}">Restore</button>`
                : `<button class="btn small danger" data-revoke="${esc(k.key)}">Revoke</button>`}
            </div>
          </td>
        </tr>`).join('');
      bindKeyActions();
    } catch (err) {
      toast(err.message, true);
    }
  }

  function bindKeyActions() {
    $$('#keysBody [data-copy]').forEach((b) => b.addEventListener('click', () => copyText(b.dataset.copy)));
    $$('#keysBody [data-toggle-devices]').forEach((b) => b.addEventListener('click', () => {
      const el = document.getElementById('dev-' + b.dataset.toggleDevices);
      if (el) el.classList.toggle('hidden');
    }));
    $$('#keysBody [data-edit]').forEach((b) => b.addEventListener('click', () => openEdit(b.dataset.edit)));
    $$('#keysBody [data-reset]').forEach((b) => b.addEventListener('click', async () => {
      if (!confirm(`Release all devices for ${b.dataset.reset}? Users will need to re-enter their key.`)) return;
      try {
        await api('/api/admin/keys/' + encodeURIComponent(b.dataset.reset), { method: 'PATCH', body: JSON.stringify({ reset_devices: true }) });
        toast('Devices released');
        loadKeys();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#keysBody [data-revoke]').forEach((b) => b.addEventListener('click', async () => {
      if (!confirm(`Revoke ${b.dataset.revoke}? The app will immediately stop working on licensed devices.`)) return;
      try {
        await api('/api/admin/keys/' + encodeURIComponent(b.dataset.revoke), { method: 'DELETE' });
        toast('Key revoked');
        loadKeys();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#keysBody [data-restore]').forEach((b) => b.addEventListener('click', async () => {
      try {
        await api('/api/admin/keys/' + encodeURIComponent(b.dataset.restore), { method: 'PATCH', body: JSON.stringify({ status: 'active' }) });
        toast('Key restored');
        loadKeys();
      } catch (err) { toast(err.message, true); }
    }));
  }

  async function copyText(text) {
    try {
      await navigator.clipboard.writeText(text);
      toast('Copied: ' + text);
    } catch (_) {
      const ta = document.createElement('textarea');
      ta.value = text; document.body.appendChild(ta); ta.select();
      try { document.execCommand('copy'); toast('Copied: ' + text); } catch (e) { toast('Copy failed', true); }
      ta.remove();
    }
  }

  const durationPreset = $('#durationPreset');
  durationPreset.addEventListener('change', () => {
    $('#customDateWrap').classList.toggle('hidden', durationPreset.value !== 'custom');
  });

  $('#generateForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    const f = e.target;
    const preset = f.duration_preset.value;
    const body = {
      count: parseInt(f.count.value, 10) || 1,
      max_devices: parseInt(f.max_devices.value, 10) || 1,
      customer: f.customer.value.trim(),
      note: f.note.value.trim(),
      prefix: f.prefix.value.trim() || 'MRCY',
      reseller: f.reseller ? f.reseller.value : ''
    };
    if (preset === 'custom') {
      if (!f.expires_at.value) { toast('Pick an expiry date', true); return; }
      body.expires_at = new Date(f.expires_at.value).toISOString();
    } else if (preset === 'lifetime') {
      body.duration_days = 'lifetime';
    } else {
      body.duration_days = parseInt(preset, 10);
    }
    try {
      const data = await api('/api/admin/keys', { method: 'POST', body: JSON.stringify(body) });
      const box = $('#generatedBox');
      box.classList.remove('hidden');
      box.innerHTML = `
        <div class="gen-head">
          <b>${data.keys.length} key${data.keys.length > 1 ? 's' : ''} generated</b>
          <button type="button" class="btn small" id="copyAllGenerated">Copy all</button>
        </div>
        <div class="gen-list">
          ${data.keys.map((k) => `<div class="gen-item"><code>${esc(k.key)}</code>
            <button type="button" class="btn small" data-copy="${esc(k.key)}">Copy</button></div>`).join('')}
        </div>`;
      $$('#generatedBox [data-copy]').forEach((b) => b.addEventListener('click', () => copyText(b.dataset.copy)));
      $('#copyAllGenerated').addEventListener('click', () => copyText(data.keys.map((k) => k.key).join('\n')));
      f.customer.value = '';
      f.note.value = '';
      f.count.value = '1';
      loadKeys();
      toast('Keys generated');
    } catch (err) {
      toast(err.message, true);
    }
  });

  let searchTimer = null;
  $('#keySearch').addEventListener('input', () => { clearTimeout(searchTimer); searchTimer = setTimeout(loadKeys, 250); });
  $('#keyStatusFilter').addEventListener('change', loadKeys);

  function openEdit(key) {
    const entry = currentKeys.find((k) => k.key === key);
    if (!entry) return;
    editingKey = key;
    $('#editKeyValue').textContent = key;
    $('#editCustomer').value = entry.customer || '';
    $('#editNote').value = entry.note || '';
    $('#editMaxDevices').value = entry.max_devices;
    $('#editExpiryMode').value = 'keep';
    $('#editDateWrap').classList.add('hidden');
    $('#editExpiresAt').value = '';
    $('#editModal').classList.remove('hidden');
  }
  $('#editClose').addEventListener('click', () => $('#editModal').classList.add('hidden'));
  $('#editExpiryMode').addEventListener('change', (e) => {
    $('#editDateWrap').classList.toggle('hidden', e.target.value !== 'custom');
  });
  $('#editForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!editingKey) return;
    const mode = $('#editExpiryMode').value;
    const body = {
      customer: $('#editCustomer').value.trim(),
      note: $('#editNote').value.trim(),
      max_devices: parseInt($('#editMaxDevices').value, 10) || 1
    };
    if (mode === 'add30') body.duration_days = 30;
    if (mode === 'add7') body.duration_days = 7;
    if (mode === 'lifetime') body.expires_at = 'lifetime';
    if (mode === 'custom') {
      if (!$('#editExpiresAt').value) { toast('Pick a date', true); return; }
      body.expires_at = new Date($('#editExpiresAt').value).toISOString();
    }
    try {
      await api('/api/admin/keys/' + encodeURIComponent(editingKey), { method: 'PATCH', body: JSON.stringify(body) });
      $('#editModal').classList.add('hidden');
      toast('Key updated');
      loadKeys();
    } catch (err) {
      toast(err.message, true);
    }
  });

  // ------------------------------------------------------------------ resellers

  let resellersCache = [];

  async function loadResellers() {
    try {
      const data = await api('/api/admin/resellers');
      resellersCache = data.resellers || [];
      $('#resellerCount').textContent = `(${resellersCache.length})`;
      const body = $('#resellersBody');
      if (!resellersCache.length) {
        body.innerHTML = '<tr><td colspan="7" class="empty">No resellers yet. Add one above.</td></tr>';
      } else {
        body.innerHTML = resellersCache.map((r) => `
          <tr>
            <td><b>${esc(r.name)}</b>${r.note ? `<br><span class="muted">${esc(r.note)}</span>` : ''}</td>
            <td>${esc(r.contact || '—')}</td>
            <td><code>${esc(r.access_code)}</code> <button class="btn ghost small" data-copy="${esc(r.access_code)}">Copy</button></td>
            <td><b>${esc(r.credits)}</b></td>
            <td>${esc(r.keys_active)} active / ${esc(r.keys_total)} total</td>
            <td><span class="badge ${r.status === 'active' ? 'active' : 'revoked'}">${esc(r.status)}</span></td>
            <td>
              <div class="actions">
                <button class="btn small" data-rs-credits="${esc(r.id)}">+ Credits</button>
                <button class="btn small" data-rs-reset="${esc(r.id)}">New Code</button>
                ${r.status === 'active'
                  ? `<button class="btn small danger" data-rs-suspend="${esc(r.id)}">Suspend</button>`
                  : `<button class="btn small ok" data-rs-activate="${esc(r.id)}">Activate</button>`}
                <button class="btn small danger" data-rs-delete="${esc(r.id)}">Delete</button>
              </div>
            </td>
          </tr>`).join('');
      }
      bindResellerActions();
      refreshResellerSelect();
    } catch (err) { toast(err.message, true); }
  }

  function refreshResellerSelect() {
    const sel = $('#keyReseller');
    if (!sel) return;
    const current = sel.value;
    sel.innerHTML = '<option value="">Direct (no reseller)</option>' +
      resellersCache.map((r) => `<option value="${esc(r.id)}">${esc(r.name)}</option>`).join('');
    if (Array.from(sel.options).some((o) => o.value === current)) sel.value = current;
  }

  function bindResellerActions() {
    $$('#resellersBody [data-copy]').forEach((b) => b.addEventListener('click', () => copyText(b.dataset.copy)));
    $$('#resellersBody [data-rs-credits]').forEach((b) => b.addEventListener('click', async () => {
      const add = prompt('How many key credits to add?', '10');
      if (add === null) return;
      try {
        await api('/api/admin/resellers/' + encodeURIComponent(b.dataset.rsCredits), { method: 'PATCH', body: JSON.stringify({ add_credits: parseInt(add, 10) || 0 }) });
        toast('Credits updated');
        loadResellers();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#resellersBody [data-rs-reset]').forEach((b) => b.addEventListener('click', async () => {
      if (!confirm('Generate a new access code? The old code will stop working.')) return;
      try {
        await api('/api/admin/resellers/' + encodeURIComponent(b.dataset.rsReset), { method: 'PATCH', body: JSON.stringify({ reset_code: true }) });
        toast('New access code generated');
        loadResellers();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#resellersBody [data-rs-suspend]').forEach((b) => b.addEventListener('click', async () => {
      try {
        await api('/api/admin/resellers/' + encodeURIComponent(b.dataset.rsSuspend), { method: 'PATCH', body: JSON.stringify({ status: 'suspended' }) });
        toast('Reseller suspended');
        loadResellers();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#resellersBody [data-rs-activate]').forEach((b) => b.addEventListener('click', async () => {
      try {
        await api('/api/admin/resellers/' + encodeURIComponent(b.dataset.rsActivate), { method: 'PATCH', body: JSON.stringify({ status: 'active' }) });
        toast('Reseller activated');
        loadResellers();
      } catch (err) { toast(err.message, true); }
    }));
    $$('#resellersBody [data-rs-delete]').forEach((b) => b.addEventListener('click', async () => {
      if (!confirm('Remove this reseller? Their keys stay valid in Key Generator.')) return;
      try {
        await api('/api/admin/resellers/' + encodeURIComponent(b.dataset.rsDelete), { method: 'DELETE' });
        toast('Reseller removed');
        loadResellers();
      } catch (err) { toast(err.message, true); }
    }));
  }

  $('#resellerForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    const f = e.target;
    try {
      const data = await api('/api/admin/resellers', {
        method: 'POST',
        body: JSON.stringify({
          name: f.name.value.trim(),
          contact: f.contact.value.trim(),
          credits: parseInt(f.credits.value, 10) || 0,
          note: f.note.value.trim()
        })
      });
      const box = $('#resellerCreated');
      box.classList.remove('hidden');
      box.innerHTML = `<div class="gen-head"><b>${esc(data.reseller.name)} added — access code</b>
          <button type="button" class="btn small" data-copy="${esc(data.reseller.access_code)}">Copy</button></div>
        <div class="gen-item"><code>${esc(data.reseller.access_code)}</code><span class="muted">credits: ${esc(data.reseller.credits)}</span></div>`;
      $$('#resellerCreated [data-copy]').forEach((b) => b.addEventListener('click', () => copyText(b.dataset.copy)));
      f.reset();
      f.credits.value = '10';
      toast('Reseller added');
      loadResellers();
    } catch (err) { toast(err.message, true); }
  });

  // ------------------------------------------------------------------ files

  let filesCache = [];

  function fmtSize(bytes) {
    if (bytes >= 1048576) return (bytes / 1048576).toFixed(1) + ' MB';
    if (bytes >= 1024) return (bytes / 1024).toFixed(1) + ' KB';
    return bytes + ' B';
  }

  async function loadFiles() {
    try {
      const data = await api('/api/admin/files');
      filesCache = data.files || [];
      $('#fileCount').textContent = `(${filesCache.length})`;
      const body = $('#filesBody');
      if (!filesCache.length) {
        body.innerHTML = '<tr><td colspan="6" class="empty">No files uploaded yet.</td></tr>';
        return;
      }
      body.innerHTML = filesCache.map((f) => `
        <tr>
          <td><b>${esc(f.name)}</b></td>
          <td><span class="badge ${f.kind === 'update' ? 'pink' : 'cyan'}">${f.kind === 'update' ? 'App Update' : 'File'}</span></td>
          <td>${esc(fmtSize(f.size))}</td>
          <td>${fmtDate(f.updated_at)}</td>
          <td style="max-width:260px;overflow-wrap:anywhere"><code>${esc(f.url)}</code></td>
          <td>
            <div class="actions">
              <button class="btn small" data-copy="${esc(f.url)}">Copy URL</button>
              <a class="btn small" href="${esc(f.url)}" target="_blank" rel="noopener">Open</a>
              <button class="btn small danger" data-del-file="${esc(f.name)}" data-kind="${esc(f.kind)}">Delete</button>
            </div>
          </td>
        </tr>`).join('');
      $$('#filesBody [data-copy]').forEach((b) => b.addEventListener('click', () => copyText(b.dataset.copy)));
      $$('#filesBody [data-del-file]').forEach((b) => b.addEventListener('click', async () => {
        if (!confirm(`Delete ${b.dataset.delFile}? Any feature or update using this file will stop working.`)) return;
        try {
          await api('/api/admin/files/' + encodeURIComponent(b.dataset.delFile) + '?kind=' + encodeURIComponent(b.dataset.kind), { method: 'DELETE' });
          toast('File deleted');
          loadFiles();
        } catch (err) { toast(err.message, true); }
      }));
    } catch (err) { toast(err.message, true); }
  }

  $('#fileUploadBtn').addEventListener('click', async () => {
    const input = $('#fileUploadInput');
    const files = Array.from(input.files || []);
    if (!files.length) { toast('Choose file(s) first', true); return; }
    const status = $('#fileUploadStatus');
    try {
      for (const file of files) {
        status.textContent = `Uploading ${file.name}… 0%`;
        await uploadFile('/api/admin/files/upload?filename=' + encodeURIComponent(file.name), file, (p) => {
          status.textContent = `Uploading ${file.name}… ${p}%`;
        });
      }
      status.textContent = `Uploaded ${files.length} file(s)`;
      input.value = '';
      toast('Upload complete');
      loadFiles();
    } catch (err) {
      status.textContent = err.message;
      toast(err.message, true);
    }
  });

  // ------------------------------------------------------------------ activity

  async function loadActivity() {
    try {
      const key = encodeURIComponent($('#activityKeyFilter').value.trim().toUpperCase());
      const data = await api(`/api/admin/activity?limit=300&key=${key}`);
      let rows = data.activity || [];
      const type = $('#activityTypeFilter').value;
      if (type === 'failed') rows = rows.filter((a) => String(a.type).includes('fail'));
      else if (type === 'feature') rows = rows.filter((a) => String(a.type).startsWith('feature'));
      else if (type === 'reseller') rows = rows.filter((a) => String(a.type).startsWith('reseller'));
      else if (type === 'file') rows = rows.filter((a) => String(a.type).startsWith('file'));
      else if (type) rows = rows.filter((a) => a.type === type);
      const body = $('#activityBody');
      if (!rows.length) {
        body.innerHTML = '<tr><td colspan="6" class="empty">No activity yet.</td></tr>';
        return;
      }
      body.innerHTML = rows.map((a) => {
        const failed = String(a.type).includes('fail');
        const cls = failed ? 'revoked' : a.type === 'activate' ? 'active' : a.type.startsWith('feature') ? 'cyan' : 'neutral';
        return `<tr>
          <td title="${esc(a.time)}">${fmtDate(a.time)}</td>
          <td><span class="badge ${cls}">${esc(a.type)}</span></td>
          <td>${a.key ? `<code>${esc(a.key)}</code>` : '—'}</td>
          <td>${a.fingerprint ? `<code>${esc(String(a.fingerprint).slice(0, 18))}…</code>` : '—'}</td>
          <td>${esc(a.ip || '—')}</td>
          <td>${esc(a.detail || '')}</td>
        </tr>`;
      }).join('');
    } catch (err) {
      toast(err.message, true);
    }
  }
  $('#activityRefresh').addEventListener('click', loadActivity);
  $('#activityTypeFilter').addEventListener('change', loadActivity);
  let activityTimer = null;
  $('#activityKeyFilter').addEventListener('input', () => { clearTimeout(activityTimer); activityTimer = setTimeout(loadActivity, 250); });

  // ------------------------------------------------------------------ update

  async function loadUpdate() {
    try {
      const data = await api('/api/admin/update');
      const u = data.update;
      $('#updEnabled').checked = !!u.enabled;
      $('#updRequired').checked = !!u.required;
      $('#updVersion').value = u.version || '';
      $('#updBuild').value = u.build || '';
      $('#updName').value = u.name || '';
      $('#updMessage').value = u.message || '';
      $('#updUrl').value = u.url || '';
      $('#uploadStatus').textContent = u.file ? `Uploaded file on server: ${u.file}` : '';
      renderUpdateLive(u, data.resolved_url);
      renderUpdateHistory(u.history || []);
    } catch (err) {
      toast(err.message, true);
    }
  }

  function renderUpdateHistory(history) {
    const body = $('#updateHistoryBody');
    if (!body) return;
    if (!history.length) {
      body.innerHTML = '<tr><td colspan="6" class="empty">No versions published yet.</td></tr>';
      return;
    }
    body.innerHTML = history.map((h) => `
      <tr>
        <td><b>${esc(h.version || '—')}</b>${h.name ? `<br><span class="muted">${esc(h.name)}</span>` : ''}</td>
        <td>${esc(h.build || 0)}</td>
        <td>${h.required ? '<span class="badge revoked">Required</span>' : '<span class="badge neutral">Optional</span>'}</td>
        <td>${h.enabled ? '<span class="badge active">Live</span>' : '<span class="badge neutral">Off</span>'}</td>
        <td style="max-width:240px;overflow-wrap:anywhere"><code>${esc(h.url || '—')}</code></td>
        <td>${fmtDate(h.saved_at)}</td>
      </tr>`).join('');
  }

  function renderUpdateLive(u, resolvedUrl) {
    const el = $('#updateLive');
    if (!u || !u.enabled) {
      el.innerHTML = `<div class="kv"><span class="k">Status</span><span><span class="badge neutral">Disabled</span></span></div>
        <p class="muted">No update is being sent to the app right now.</p>`;
      return;
    }
    const url = resolvedUrl || u.url || (u.file ? location.origin + '/updates/' + encodeURIComponent(u.file) : '');
    el.innerHTML = `
      <div class="kv"><span class="k">Status</span><span><span class="badge active">Enabled</span> ${u.required ? '<span class="badge revoked">Required</span>' : '<span class="badge neutral">Optional</span>'}</span></div>
      <div class="kv"><span class="k">New version</span><span><b>${esc(u.version || '—')}</b> (build ${esc(u.build || 0)})</span></div>
      <div class="kv"><span class="k">Update name</span><span>${esc(u.name || 'MRCY External Update')}</span></div>
      <div class="kv"><span class="k">Download URL</span><span style="max-width:320px;overflow-wrap:anywhere">${url ? esc(url) : '—'}</span></div>
      <div class="kv"><span class="k">Last changed</span><span>${fmtDate(u.updated_at)}</span></div>
      <div class="kv"><span class="k">App receives</span><span>${u.required ? 'update_required: true → UPDATE REQUIRED screen' : 'update_url only → silent background download'}</span></div>`;
  }

  $('#updateForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    const body = {
      enabled: $('#updEnabled').checked,
      required: $('#updRequired').checked,
      version: $('#updVersion').value.trim(),
      build: parseInt($('#updBuild').value, 10) || 0,
      name: $('#updName').value.trim(),
      message: $('#updMessage').value.trim(),
      url: $('#updUrl').value.trim()
    };
    try {
      const data = await api('/api/admin/update', { method: 'PUT', body: JSON.stringify(body) });
      toast('Update settings saved');
      renderUpdateLive(data.update, data.resolved_url);
    } catch (err) {
      toast(err.message, true);
    }
  });

  $('#updFile').addEventListener('change', async (e) => {
    const file = e.target.files && e.target.files[0];
    if (!file) return;
    const status = $('#uploadStatus');
    status.textContent = `Uploading ${file.name}… 0%`;
    try {
      const data = await uploadFile('/api/admin/update/upload?filename=' + encodeURIComponent(file.name), file, (p) => {
        status.textContent = `Uploading ${file.name}: ${p}%`;
      });
      status.textContent = `Uploaded: ${data.file} (${(data.size / 1048576).toFixed(1)} MB)`;
      toast('File uploaded — served at ' + data.url);
      loadUpdate();
    } catch (err) {
      status.textContent = err.message;
      toast(err.message, true);
    }
    e.target.value = '';
  });

  // ------------------------------------------------------------------ settings

  async function loadSettings() {
    try {
      const s = await api('/api/admin/settings');
      const base = s.effective_public_url || location.origin;
      $('#settingsServer').innerHTML = `
        <div class="kv"><span class="k">Dashboard URL</span><span>${esc(location.origin)}</span></div>
        <div class="kv"><span class="k">Effective server URL</span><span>${esc(base)}</span></div>
        <div class="kv"><span class="k">HMAC secret</span><span><code>${esc(s.hmac_secret_masked)}</code> (${esc(s.hmac_secret_source)})</span></div>
        <div class="kv"><span class="k">GitHub DB backup</span><span>${s.github_backup ? 'On — ' + esc(s.github_backup_repo) : 'Off'}</span></div>
        <form id="publicUrlForm" class="stack" style="margin-top:12px">
          <label>Public URL override (optional — leave empty to auto-detect)
            <input type="url" id="publicUrlInput" placeholder="${esc(base)}" value="${esc(s.public_url || '')}">
          </label>
          <div class="form-actions"><button type="submit" class="btn">Save Public URL</button></div>
        </form>
        <p class="muted" style="margin-bottom:0">In the iOS app this URL is resolved automatically from the lookup file (or pinned via <code>MercyLicenseServerURL</code> in <code>Info.plist</code>).</p>`;
      $('#publicUrlForm').addEventListener('submit', async (e) => {
        e.preventDefault();
        try {
          await api('/api/admin/settings', { method: 'POST', body: JSON.stringify({ public_url: $('#publicUrlInput').value.trim() }) });
          toast('Public URL saved');
          loadSettings();
        } catch (err) { toast(err.message, true); }
      });
      $('#secretValue').value = '';
      $('#secretValue').placeholder = s.hmac_secret_source === 'env' ? 'Controlled by LICENSE_HMAC_SECRET env var' : 'enter new shared secret';

      $('#endpointsBody').innerHTML = `
        <p class="muted">Base URL for the app: <code>${esc(base)}</code></p>
        <div class="kv"><span class="k">Activate</span><code>POST ${esc(base)}/api/v1/licenses/activate</code></div>
        <div class="kv"><span class="k">Verify</span><code>POST ${esc(base)}/api/v1/licenses/verify</code></div>
        <div class="kv"><span class="k">Deactivate</span><code>POST ${esc(base)}/api/v1/licenses/deactivate</code></div>
        <div class="kv"><span class="k">Game patch options</span><code>GET ${esc(base)}/api/public/v1/patch/options?category=free_fire_india</code></div>
        <div class="kv"><span class="k">Games &amp; features</span><code>GET ${esc(base)}/api/v1/games</code></div>
        <div class="kv"><span class="k">Feature files</span><code>GET ${esc(base)}/files/&lt;file&gt;</code></div>
        <div class="kv"><span class="k">Update info</span><code>GET ${esc(base)}/api/v1/app/update?version=3.2.10</code></div>
        <div class="kv"><span class="k">Health check</span><code>GET ${esc(base)}/api/v1/health</code></div>`;
    } catch (err) {
      toast(err.message, true);
    }
  }

  $('#passwordForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    $('#pwStatus').textContent = '';
    try {
      await api('/api/admin/password', {
        method: 'POST',
        body: JSON.stringify({ current: $('#pwCurrent').value, password: $('#pwNew').value })
      });
      $('#pwCurrent').value = '';
      $('#pwNew').value = '';
      $('#pwStatus').textContent = 'Password updated.';
      toast('Password updated');
    } catch (err) {
      $('#pwStatus').textContent = err.message;
      toast(err.message, true);
    }
  });

  $('#secretForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    $('#secretStatus').textContent = '';
    try {
      await api('/api/admin/settings', { method: 'POST', body: JSON.stringify({ hmac_secret: $('#secretValue').value.trim() }) });
      $('#secretValue').value = '';
      $('#secretStatus').textContent = 'Secret saved. Remember: the app must be rebuilt with the same secret.';
      toast('Secret saved');
      loadSettings();
    } catch (err) {
      $('#secretStatus').textContent = err.message;
      toast(err.message, true);
    }
  });

  $('#refreshBtn').addEventListener('click', () => refreshAll());

  // ------------------------------------------------------------------ boot

  (async function boot() {
    if (!token) { showLogin(); return; }
    try {
      await api('/api/admin/overview');
      showApp();
      await refreshAll();
    } catch (_) {
      showLogin();
    }
  })();
})();
