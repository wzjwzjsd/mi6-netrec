/* Nura Recovery Web - overview page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var state = null;
  var images = null;
  var backups = null;
  var listsAt = 0;
  var listsLoading = false;
  var lastCounts = '';
  var STORE_KEY = 'netrec.lastops';

  function $(id) { return document.getElementById(id); }
  function loadStore() {
    try {
      var s = JSON.parse(localStorage.getItem(STORE_KEY) || '{}');
      return s && typeof s === 'object' ? s : {};
    } catch (e) { return {}; }
  }
  function saveStore(s) {
    try { localStorage.setItem(STORE_KEY, JSON.stringify(s)); } catch (e) {}
  }
  function isTerminal(s) { return s === 'done' || s === 'error' || s === 'cancelled'; }

  function recordOps(st) {
    var store = loadStore();
    var dirty = false;
    function rec(kind, d, extra) {
      if (!d || !d.state || d.state === 'idle') return;
      if (!isTerminal(d.state)) return;
      var sig = [d.opid || '', d.state, d.error || '', d.image || d.name || '', d.target || d.partition || '', d.md5 || d.verify_md5 || ''].join('|');
      if (store[kind] && store[kind].sig === sig) return;
      store[kind] = Object.assign({
        sig: sig, ts: Date.now(), state: d.state, error: d.error || '',
        image: d.image || '', name: d.name || '', target: d.target || '',
        partition: d.partition || '', dryrun: !!d.dryrun, dest: d.dest || '',
        md5: d.md5 || d.verify_md5 || ''
      }, extra || {});
      dirty = true;
    }
    rec('flash', st.flash);
    rec('backup', st.backup);
    rec('restore', st.restore);
    if (dirty) saveStore(store);
    return store;
  }

  function renderConn(st) {
    var net = st.network || {};
    var svcs = st.services || {};
    var connected = Common.isConnected(st);
    var ip = net.ip || '';
    $('connSsid').textContent = connected ? (net.ssid || '—') : t('status.disconnected');
    $('connSignal').textContent = connected ? Common.fmtSignal(net.signal) : t('common.dash');
    $('connIp').textContent = connected && ip ? ip : t('common.dash');
    $('connGw').textContent = connected ? (net.gateway || net.gw || t('common.dash')) : t('common.dash');
    $('connSsh').textContent = connected && ip ? 'ssh root@' + ip : t('common.dash');
    var web = $('connWeb');
    web.textContent = location.origin;
    web.href = location.origin;
    var ports = (svcs.ssh_ports && svcs.ssh_ports.length) ? svcs.ssh_ports.join(' / ') : '22 / 2222';
    $('connPorts').textContent = t('dash.ports', { ports: ports });
    var sig = Number(net.signal);
    var pctValid = isFinite(sig) && sig >= 0;
    $('tileWifiMain').textContent = connected ? (net.ssid || '—') : t('status.disconnected');
    $('tileWifiSub').textContent = connected
      ? t('status.connected') + (pctValid ? ' · ' + t('dash.signal') + ' ' + Common.fmtSignal(sig) : '')
      : t('status.disconnected');
    var stor = st.storage || {};
    var free = Number(stor.cache_free || 0);
    $('tileStorageMain').textContent = t('dash.available', { size: Common.fmtBytes(free) });
    $('tileStorageSub').textContent = t('dash.img_bk', {
      i: Number(stor.images_count || 0), b: Number(stor.backups_count || 0)
    });
    $('tileImgMain').textContent = t('dash.img_bk', {
      i: Number(stor.images_count || 0), b: Number(stor.backups_count || 0)
    });
    var sshUp = !!svcs.ssh;
    var webPort = svcs.web_port || 8080;
    var webUp = svcs.web !== false;
    var allOk = sshUp && webUp;
    $('tileSvcMain').innerHTML = sshUp
      ? '<span class="ok-text">' + Common.esc(t('dash.ssh_running')) + '</span>'
      : '<span class="danger-text">' + Common.esc(t('dash.ssh_stopped')) + '</span>';
    $('tileSvcSub').innerHTML = (webUp
      ? '<span class="ok-text">' + Common.esc(t('dash.web_running')) + '</span>'
      : '<span class="danger-text">' + Common.esc(t('dash.web_stopped')) + '</span>') +
      ' · :' + Common.esc(webPort) + ' · ' + Common.esc(allOk ? t('dash.services_ok') : t('dash.services_issue'));
  }

  function renderLock(st) {
    var li = Common.lockInfo(st);
    var card = $('lockCard');
    card.className = 'card lock-card ' + (li.busy ? (li.isWeb ? 'state-web' : 'state-device') : 'state-idle');
    var tag = $('lockTag');
    tag.textContent = li.busy ? (li.isWeb ? t('lock.web') : t('lock.device')) : t('lock.idle');
    tag.className = 'tag ' + (li.busy ? (li.isWeb ? 'accent' : 'warn') : 'ok');
    $('lockDesc').textContent = li.busy ? t('lock.busy_desc') : t('lock.desc');
    var note = $('lockNote');
    note.textContent = li.busy ? Common.lockDetail(st) : '';
    note.style.color = li.isWeb ? 'var(--accent)' : 'var(--warn-text)';
    var reason = Common.lockReason(st);
    ['lockFlashBtn', 'lockNetBtn', 'lockRebootBtn'].forEach(function (id) {
      var b = $(id);
      b.disabled = li.busy;
      if (li.busy) b.setAttribute('title', reason); else b.removeAttribute('title');
    });
    var rb = $('dashRebootBtn');
    rb.disabled = li.busy;
    if (li.busy) rb.setAttribute('title', reason); else rb.removeAttribute('title');
  }

  function stateLabel(s) {
    if (s === 'done') return t('dash.op_state_done');
    if (s === 'error') return t('dash.op_state_error');
    if (s === 'cancelled') return t('dash.op_state_cancelled');
    return t('dash.op_state_running');
  }
  function buildRecent(st) {
    var store = loadStore();
    var items = [];
    function activeAdd(kind, d, title, sub) {
      if (!d || !d.state || d.state === 'idle' || isTerminal(d.state)) return;
      var pct = Number(d.percent || 0);
      items.push({
        kind: kind, active: true, state: d.state,
        title: title, sub: sub + (pct ? ' · ' + pct + '%' : ''),
        tag: stateLabel(d.state), tagCls: d.state === 'error' ? 'danger-text' : (d.state === 'cancelled' ? 'warn-text' : 'ok-text')
      });
    }
    var fl = st.flash || {};
    activeAdd('flash', fl,
      t('dash.op_flash', { target: fl.target || '—' }) + (fl.image ? ' · ' + fl.image : ''),
      t(fl.dryrun ? 'dash.mode_dryrun' : 'dash.mode_real'));
    var bk = st.backup || {};
    activeAdd('backup', bk,
      t('dash.op_backup', { part: bk.partition || '—' }) + (bk.name ? ' · ' + bk.name : ''),
      t(bk.dest === 'stream' ? 'dash.mode_stream' : 'dash.mode_cache'));
    var rs = st.restore || {};
    activeAdd('restore', rs,
      t('dash.op_restore', { part: rs.partition || '—' }) + (rs.name ? ' · ' + rs.name : ''),
      '');

    ['flash', 'backup', 'restore'].forEach(function (kind) {
      var d = store[kind];
      if (!d) return;
      var title = '', sub = '';
      if (kind === 'flash') {
        title = t('dash.op_flash', { target: d.target || '—' }) + (d.image ? ' · ' + d.image : '');
        sub = t(d.dryrun ? 'dash.mode_dryrun' : 'dash.mode_real') + ' · ' + Common.fmtTime(d.ts);
      } else if (kind === 'backup') {
        title = t('dash.op_backup', { part: d.partition || '—' }) + (d.name ? ' · ' + d.name : '');
        sub = t(d.dest === 'stream' ? 'dash.mode_stream' : 'dash.mode_cache') + ' · ' + Common.fmtTime(d.ts);
      } else {
        title = t('dash.op_restore', { part: d.partition || '—' }) + (d.name ? ' · ' + d.name : '');
        sub = Common.fmtTime(d.ts);
      }
      items.push({
        kind: kind, active: false, state: d.state, title: title, sub: sub,
        tag: stateLabel(d.state),
        tagCls: d.state === 'error' ? 'danger-text' : (d.state === 'cancelled' ? 'warn-text' : 'ok-text'),
        ts: d.ts || 0
      });
    });
    items.sort(function (a, b) {
      if (a.active !== b.active) return a.active ? -1 : 1;
      return (b.ts || 0) - (a.ts || 0);
    });
    return items.slice(0, 3);
  }
  function renderRecent(st) {
    var box = $('recentList');
    var items = buildRecent(st);
    if (!items.length) {
      box.innerHTML = '<div class="empty">' + Common.esc(t('dash.recent_empty')) + '</div>';
      return;
    }
    box.innerHTML = items.map(function (it) {
      return '<div class="task-item"><span class="ic">' + Common.icon(it.kind, 16) + '</span>' +
        '<div class="tx"><b title="' + Common.esc(it.title) + '">' + Common.esc(it.title) + '</b>' +
        '<span class="sub">' + Common.esc(it.sub) + '</span></div>' +
        '<span class="st ' + it.tagCls + '">' + Common.esc(it.tag) + '</span></div>';
    }).join('');
  }

  function renderMini() {
    var st = state || {};
    var stor = st.storage || {};
    var imgN = images ? images.length : Number(stor.images_count || 0);
    var bkN = backups ? backups.length : Number(stor.backups_count || 0);
    $('imgCount').textContent = t('dash.count_saved', { n: imgN });
    $('bkCount').textContent = t('dash.count_saved', { n: bkN });
    function miniEmpty(loaded, count, emptyKey) {
      if (!loaded && count > 0) return '<div class="mini-row"><span class="sz">' + Common.esc(t('common.loading')) + '</span></div>';
      return '<div class="mini-row"><span class="sz">' + Common.esc(t(emptyKey)) + '</span></div>';
    }
    var imgRows = $('imgRows');
    if (images && images.length) {
      imgRows.innerHTML = images.slice(0, 2).map(function (im) {
        return '<div class="mini-row"><span class="nm" title="' + Common.esc(im.name) + '">' + Common.esc(im.name) + '</span>' +
          '<span class="sz">' + Common.esc(Common.fmtBytes(im.size)) + '</span></div>';
      }).join('');
    } else {
      imgRows.innerHTML = miniEmpty(images !== null, imgN, 'dash.empty_images');
    }
    var bkRows = $('bkRows');
    if (backups && backups.length) {
      bkRows.innerHTML = backups.slice(0, 2).map(function (bk) {
        return '<div class="mini-row"><span class="nm" title="' + Common.esc(bk.name) + '">' + Common.esc(bk.name) + '</span>' +
          '<span class="sz">' + Common.esc(Common.fmtBytes(bk.size)) + '</span></div>';
      }).join('');
    } else {
      bkRows.innerHTML = miniEmpty(backups !== null, bkN, 'dash.empty_backups');
    }
  }
  function maybeLoadLists(st, force) {
    var stor = st.storage || {};
    var counts = (stor.images_count || 0) + '/' + (stor.backups_count || 0);
    if (!force && listsLoading) return;
    if (!force && listsAt && counts === lastCounts && Date.now() - listsAt < 5000) return;
    if (!force && counts === lastCounts && listsAt && Date.now() - listsAt < 5000) return;
    listsLoading = true;
    lastCounts = counts;
    listsAt = Date.now();
    Promise.all([
      API.get('/api/images').then(function (d) { return (d && d.images) || []; }, function () { return null; }),
      API.get('/api/backups').then(function (d) { return (d && d.backups) || []; }, function () { return null; })
    ]).then(function (res) {
      listsLoading = false;
      if (res[0] !== null) images = res[0];
      if (res[1] !== null) backups = res[1];
      renderMini();
    });
  }

  function render() {
    if (!state) return;
    renderConn(state);
    renderLock(state);
    renderRecent(state);
    renderMini();
  }

  function onStatus(st) {
    state = st;
    recordOps(st);
    render();
    maybeLoadLists(st, false);
  }

  Common.initShell({ page: 'overview', docTitleKey: 'dash.doc_title', onStatus: onStatus });
  I18N.onChange(function () { if (state) render(); });

  $('goFlashBtn').addEventListener('click', function () { Common.go('/flash'); });
  $('goBackupBtn').addEventListener('click', function () { Common.go('/backup'); });
  $('lockHelpBtn').addEventListener('click', Common.openLockHelp);
  $('lockFlashBtn').addEventListener('click', function () { Common.go('/flash'); });
  $('lockNetBtn').addEventListener('click', function () { Common.go('/network'); });
  $('lockRebootBtn').addEventListener('click', Common.openRebootConfirm);
  $('dashRebootBtn').addEventListener('click', Common.openRebootConfirm);
  $('dashSettingsBtn').addEventListener('click', function () { Common.go('/settings'); });
  $('manageImagesBtn').addEventListener('click', function () { Common.go('/flash'); });
  $('manageBackupsBtn').addEventListener('click', function () { Common.go('/backup'); });
})();
