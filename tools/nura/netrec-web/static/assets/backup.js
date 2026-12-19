/* Nura Recovery Web - backup & restore page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var state = null;
  var backups = null;
  var backupsLoading = false;
  var lastBkCount = null;
  var dest = 'cache';
  var stage = 'main';
  var op = null;
  var bkStatus = null;
  var rsStatus = null;
  var offer = null;
  var resultObj = null;
  var recent = [];
  var recentKeys = {};
  var pollTimer = null;
  var pollBusy = false;
  var streamFrame = null;
  var lockSig = '';

  function $(id) { return document.getElementById(id); }
  function esc(s) { return Common.esc(s); }
  function isTerminal(s) { return s === 'done' || s === 'error' || s === 'cancelled'; }
  function activeBackupState(s) { return s === 'running' || s === 'verifying' || s === 'offer'; }
  function activeRestoreState(s) { return s === 'precheck' || s === 'running' || s === 'verifying'; }
  function lockBusy() { return Common.lockInfo(state || {}).busy; }
  function lockReason() { return Common.lockReason(state || {}); }
  function apiErrText(err) { return API.errorText(err, { status: true }); }
  function pad(n) { return (n < 10 ? '0' : '') + n; }
  function fmtStamp(mtime) {
    var n = Number(mtime);
    if (!isFinite(n) || n <= 0) return '';
    var d = new Date(n > 1e12 ? n : n * 1000);
    if (isNaN(d.getTime())) return '';
    return pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }
  function fmtDateTime(ms) {
    var d = new Date(ms || Date.now());
    if (isNaN(d.getTime())) return '';
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' +
      pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
  }
  function fmtSpeed(v) {
    var n = Number(v || 0);
    if (!isFinite(n) || n <= 0) return t('common.dash');
    return Common.fmtBytes(n) + '/s';
  }
  function fmtEta(d, totalFallback) {
    d = d || {};
    var total = Number(d.total || totalFallback || 0), written = Number(d.written || 0), speed = Number(d.speed || 0);
    if (!(speed > 0) || !(total > written)) return t('common.dash');
    var sec = Math.max(1, Math.ceil((total - written) / speed));
    return t('flash.eta_sec', { n: sec });
  }
  function triggerDownload(url) {
    var a = document.createElement('a');
    a.href = url;
    a.style.display = 'none';
    document.body.appendChild(a);
    try { a.click(); } catch (e) {}
    setTimeout(function () { if (a.parentNode) a.parentNode.removeChild(a); }, 500);
  }
  function startStreamDownload(url) {
    stopStreamDownload();
    var f = document.createElement('iframe');
    f.style.display = 'none';
    f.setAttribute('title', 'backup-download');
    f.src = url;
    document.body.appendChild(f);
    streamFrame = f;
  }
  function stopStreamDownload() {
    if (!streamFrame) return;
    try { streamFrame.src = 'about:blank'; } catch (e) {}
    if (streamFrame.parentNode) streamFrame.parentNode.removeChild(streamFrame);
    streamFrame = null;
  }

  /* ---------- main list / create ---------- */
  function renderSpace() {
    var stor = (state && state.storage) || {};
    var txt = t('bk.space', {
      size: stor.cache_free === undefined ? t('common.dash') : Common.fmtBytes(Number(stor.cache_free || 0))
    });
    if ($('bkSpace')) $('bkSpace').textContent = txt;
    if ($('bkSpace2')) $('bkSpace2').textContent = txt;
  }
  function clearCreateError() {
    var el = $('bkCreateError');
    if (el) { el.classList.add('hidden'); el.textContent = ''; }
  }
  function showCreateError(msg, hintKey) {
    var el = $('bkCreateError');
    if (!el) return;
    el.classList.remove('hidden');
    el.textContent = msg + (hintKey ? ' ' + t(hintKey) : '');
  }
  function renderParts() {
    var li = Common.lockInfo(state || {});
    var reason = lockReason();
    var busy = li.busy || (op && activeOp());
    var partsInfo = (state && state.partitions) || {};
    Array.prototype.forEach.call(document.querySelectorAll('#bkDestSeg button'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-d') === dest);
      b.disabled = busy;
      if (li.busy) b.title = reason; else b.removeAttribute('title');
    });
    Array.prototype.forEach.call(document.querySelectorAll('#partsList .part'), function (row) {
      var part = row.getAttribute('data-part') ||
        ((row.querySelector('button[data-part]') || {}).getAttribute ? row.querySelector('button[data-part]').getAttribute('data-part') : '');
      var btn = row.querySelector('button[data-act="backup"]');
      if (!btn) return;
      var p = btn.getAttribute('data-part');
      var cap = row.querySelector('.cap');
      if (cap) {
        var psz = partsInfo[p] && Number(partsInfo[p].size || 0);
        cap.textContent = psz > 0 ? Common.fmtBytes(psz) : '';
      }
      var dis = busy;
      var title = '';
      if (p === 'system' && dest === 'cache') {
        dis = true;
        title = t('bk.system_only_stream');
      } else if (li.busy) {
        title = reason;
      } else if (busy) {
        title = t('bk.wait_current');
      }
      btn.disabled = dis;
      if (title) btn.title = title; else btn.removeAttribute('title');
    });
    var sysSub = $('sysSub');
    if (sysSub) {
      sysSub.textContent = dest === 'cache' ? t('bk.system_only_stream') : t('bk.part_sub');
      sysSub.className = 'sub' + (dest === 'cache' ? ' warn-text' : '');
    }
  }
  function renderBackups() {
    var box = $('bkRows');
    if (!box) return;
    var li = Common.lockInfo(state || {});
    var reason = lockReason();
    var arr = backups || [];
    $('bkListCount').textContent = t('bk.list_count', { n: arr.length });
    if (!arr.length) {
      box.innerHTML = '<div class="empty">' + esc(backups === null && backupsLoading ? t('common.loading') : t('bk.empty')) +
        '<div class="muted" style="margin-top:6px">' + esc(t('bk.empty_hint')) + '</div></div>';
      return;
    }
    box.innerHTML = arr.map(function (bk) {
      var isStock = !!bk.stock || bk.name === 'recovery-orig.img';
      var dis = li.busy ? ' disabled' : '';
      var title = li.busy ? ' title="' + esc(reason) + '"' : '';
      return '<div class="bk' + (isStock ? ' orig' : '') + '">' +
        '<div class="bk-top">' +
          '<span class="bk-name" title="' + esc(bk.name) + '">' + esc(bk.name) + '</span>' +
          '<span class="ptag' + (isStock ? ' orig' : '') + '">' + esc(bk.partition || '—') +
            (isStock ? ' · ' + esc(t('bk.tag_stock')) : '') + '</span>' +
          '<span class="spacer"></span>' +
          '<span class="mono muted">' + esc(fmtStamp(bk.mtime)) + '</span>' +
        '</div>' +
        '<div class="bk-meta"><span>' + esc(Common.fmtBytes(bk.size)) + '</span>' +
          '<span>md5 <span class="mono">' + esc(bk.md5 || t('common.dash')) + '</span></span></div>' +
        '<div class="bk-actions">' +
          '<button type="button" class="btn" data-act="download" data-name="' + esc(bk.name) + '">' + esc(t('bk.download_pc')) + '</button>' +
          '<button type="button" class="btn btn-accent" data-act="restore" data-name="' + esc(bk.name) + '"' + dis + title + '>' + esc(t('bk.restore_btn')) + '</button>' +
          '<button type="button" class="btn btn-danger-out" data-act="delete" data-name="' + esc(bk.name) + '"' + dis + title + '>' + esc(t('bk.delete_btn')) + '</button>' +
        '</div>' +
      '</div>';
    }).join('');
  }
  function findBackup(name) {
    if (!backups) return null;
    for (var i = 0; i < backups.length; i++) if (backups[i].name === name) return backups[i];
    return null;
  }
  function stockInfo() {
    var st = state || {};
    var sb = st.stock_backup || {};
    var item = null;
    var arr = backups || [];
    for (var i = 0; i < arr.length; i++) {
      if (arr[i].name === (sb.name || 'recovery-orig.img') || arr[i].stock) { item = arr[i]; break; }
    }
    var name = sb.name || (item && item.name) || 'recovery-orig.img';
    var available = !!sb.available || !!item;
    if (item && (sb.available === undefined)) available = true;
    if (sb.available === false && !item) available = false;
    return {
      available: available,
      item: item,
      name: name,
      md5: sb.md5 || (item && item.md5) || '',
      source: sb.source || (item && item.source) || '',
      size: item ? item.size : 0
    };
  }
  function renderOrig() {
    var box = $('origBody');
    if (!box) return;
    var li = Common.lockInfo(state || {});
    var reason = lockReason();
    var si = stockInfo();
    if (si.available) {
      var ram = si.source === 'ram' || (si.source && si.source.indexOf('/images') === 0);
      var meta = esc(si.name);
      if (si.size) meta += ' · ' + esc(Common.fmtBytes(si.size));
      if (si.md5) meta += ' · md5 <span class="mono">' + esc(si.md5) + '</span>';
      meta += '<br>' + esc(ram ? t('bk.orig_note_ram') : t('bk.orig_available', { name: si.name }));
      var dis = li.busy || (op && activeOp());
      var title = li.busy ? reason : (op && activeOp() ? t('bk.wait_current') : '');
      box.innerHTML = '<div class="orig-meta">' + meta + '</div>' +
        '<button type="button" class="btn btn-warn" data-act="orig-restore"' + (dis ? ' disabled' : '') +
        (title ? ' title="' + esc(title) + '"' : '') + '>' + esc(t('bk.orig_restore_btn')) + '</button>';
    } else {
      box.innerHTML = '<div class="orig-meta"><b>' + esc(t('bk.orig_missing_title')) + '</b><br>' +
        esc(t('bk.orig_missing_text')) + '</div>' +
        '<button type="button" class="btn" data-act="orig-help">' + esc(t('bk.orig_missing_btn')) + '</button>';
    }
  }
  function fetchBackups(showToast) {
    if (backupsLoading) return Promise.resolve();
    backupsLoading = true;
    return API.get('/api/backups').then(function (d) {
      backupsLoading = false;
      backups = (d && d.backups) || [];
      lastBkCount = backups.length;
      renderBackups();
      renderOrig();
      if (showToast) Common.toast(t('common.refreshed'));
    }, function (err) {
      backupsLoading = false;
      if (backups === null) backups = [];
      renderBackups();
      renderOrig();
      if (err && err.status === 401) return;
      if (showToast) Common.toast(apiErrText(err), 'err');
    });
  }

  /* ---------- offer banner ---------- */
  function offerFrom(src) {
    return {
      partition: src.partition || '', name: src.name || '',
      total: Number(src.total || 0),
      download_url: src.download_url || '', offer_token: src.offer_token || '',
      expires_in: Number(src.expires_in || 0), expires_at: src.expires_at || '',
      owner: src.owner || '', opid: src.opid || '', localDeadline: offer && offer.localDeadline || 0
    };
  }
  function offerTtlSec() {
    if (!offer) return 0;
    if (offer.expires_at !== undefined && offer.expires_at !== null && offer.expires_at !== '') {
      var ea = Number(offer.expires_at);
      if (isFinite(ea) && ea > 1000000000) return Math.max(0, Math.floor(ea - Date.now() / 1000));
    }
    if (offer.localDeadline) return Math.max(0, Math.floor((offer.localDeadline - Date.now()) / 1000));
    return Math.max(0, Number(offer.expires_in || 0));
  }
  function renderOffer() {
    var bar = $('offerBanner');
    if (!bar) return;
    if (!offer || (op && op.fromOffer && op.kind === 'stream')) {
      bar.classList.add('hidden');
      return;
    }
    bar.classList.remove('hidden');
    $('offerTitle').textContent = t('bk.offer_title', { part: offer.partition || '—' });
    $('offerSub').textContent = t('bk.offer_sub', { name: offer.name || t('common.dash') });
    var ttl = offerTtlSec();
    var ttlEl = $('offerTtl');
    ttlEl.textContent = ttl > 0 ? t('bk.offer_ttl', { n: ttl }) : t('bk.offer_expired');
    ttlEl.className = 'tag ' + (ttl > 0 ? 'warn' : 'red');
    $('offerAcceptBtn').disabled = ttl <= 0;
  }
  function acceptOffer() {
    if (!offer) return;
    if (offerTtlSec() <= 0) {
      Common.toast(t('bk.offer_expired'), 'err');
      Common.refreshStatus();
      return;
    }
    var o = offer;
    offer = null;
    renderOffer();
    op = {
      kind: 'stream', partition: o.partition, name: o.name, total: o.total, size: o.total,
      md5: '', stock: false, startedAt: Date.now(), fromOffer: true,
      download_url: o.download_url, owner: o.owner || 'gui'
    };
    recent = []; recentKeys = {};
    resultObj = null; bkStatus = null;
    startStreamDownload(o.download_url);
    renderBackupProgress({ state: 'running', percent: 0, written: 0, total: o.total, speed: 0 });
    showStage('progress');
    startBkPolling();
    Common.refreshStatus();
  }
  function cancelOffer() {
    if (!offer) return;
    API.post('/api/backups/stream-cancel', {}).then(function () {
      offer = null;
      renderOffer();
      stopBkPolling();
      Common.toast(t('bk.offer_cancelled'));
      Common.refreshStatus();
    }, function (err) {
      Common.toast(apiErrText(err), 'err');
    });
  }

  /* ---------- create backup ---------- */
  function activeOp() { return !!op && (op.kind === 'restore' ? activeRestoreState((rsStatus && rsStatus.state) || 'running') : activeBackupState((bkStatus && bkStatus.state) || 'running')); }
  function startBackup(partition) {
    if (lockBusy()) { Common.toast(lockReason()); return; }
    if (op && activeOp()) { Common.toast(t('bk.wait_current')); return; }
    if (dest === 'cache' && partition === 'system') {
      Common.toast(t('bk.system_only_stream'), 'err');
      showCreateError(t('err.stream-only'), 'bk.err_stream_only_hint');
      return;
    }
    clearCreateError();
    if (dest === 'cache') startBackupCache(partition, false);
    else startBackupStream(partition);
  }
  function handleCreateErr(err, partition, destKind) {
    if (err && err.status === 401) { API.redirectLogin(); return; }
    if (err && err.error === 'exists' && destKind === 'cache') {
      openOverwriteBackup(partition);
      return;
    }
    if (err && err.status === 423) Common.refreshStatus();
    var tok = (err && err.error) || '';
    var base = apiErrText(err);
    if (tok === 'no-space') showCreateError(base, 'bk.err_no_space_hint');
    else if (tok === 'stream-only') showCreateError(base, 'bk.err_stream_only_hint');
    else showCreateError(base + ' ' + t('bk.err_hint'));
  }
  function startBackupCache(partition, overwrite) {
    var body = { partition: partition, dest: 'cache' };
    if (overwrite) body.overwrite = true;
    API.post('/api/backups', body).then(function (res) {
      clearCreateError();
      recent = []; recentKeys = {};
      resultObj = null; bkStatus = null; offer = null; renderOffer();
      op = {
        kind: 'cache', partition: (res && res.partition) || partition,
        name: (res && res.name) || '', total: Number((res && res.total) || 0),
        size: Number((res && res.total) || 0), md5: '', stock: false,
        startedAt: Date.now(), owner: (res && res.owner) || 'web',
        opid: (res && res.opid) || ''
      };
      renderBackupProgress({ state: 'running', percent: 0, written: 0, total: op.total, speed: 0 });
      showStage('progress');
      startBkPolling();
      Common.refreshStatus();
    }, function (err) {
      handleCreateErr(err, partition, 'cache');
    });
  }
  function startBackupStream(partition) {
    API.post('/api/backups', { partition: partition, dest: 'stream' }).then(function (res) {
      clearCreateError();
      recent = []; recentKeys = {};
      resultObj = null; bkStatus = null; offer = null; renderOffer();
      op = {
        kind: 'stream', partition: (res && res.partition) || partition,
        name: (res && res.name) || '', total: Number((res && res.total) || 0),
        size: Number((res && res.total) || 0), md5: '', stock: false,
        startedAt: Date.now(), owner: (res && res.owner) || 'web',
        opid: (res && res.opid) || '', fromOffer: false,
        download_url: (res && res.download_url) || ''
      };
      startStreamDownload(op.download_url);
      renderBackupProgress({ state: 'running', percent: 0, written: 0, total: op.total, speed: 0 });
      showStage('progress');
      startBkPolling();
      Common.refreshStatus();
    }, function (err) {
      handleCreateErr(err, partition, 'stream');
    });
  }
  function openOverwriteBackup(partition) {
    var body = '<p class="lead">' + esc(t('bk.overwrite_sub')) + '</p>' +
      '<div class="conseq warn">' + esc(t('bk.overwrite_conseq')) + '</div>';
    Common.confirmDialog({
      kicker: t('bk.overwrite_kicker'),
      title: t('bk.overwrite_title', { name: partition }),
      tone: 'warn', body: body, confirmText: t('bk.overwrite_btn'),
      confirmStyle: 'warn', busyText: t('common.busy'), dismissible: false,
      onConfirm: function (ctrl) {
        ctrl.close();
        startBackupCache(partition, true);
      }
    });
  }

  /* ---------- restore ---------- */
  function partOptions(selected) {
    return ['boot', 'recovery', 'system'].map(function (p) {
      return '<option value="' + p + '"' + (p === selected ? ' selected' : '') + '>' + p + '</option>';
    }).join('');
  }
  function openRestoreModal(item) {
    if (!item || !item.name) return;
    var defaultPart = ['boot', 'recovery', 'system'].indexOf(item.partition) >= 0 ? item.partition : 'recovery';
    var loc = (item.stock ? t('bk.restore_orig_suffix') + ' · ' : '') + '/cache/backups';
    var rows = '<div class="drow"><dt>' + esc(t('bk.restore_backup')) + '</dt><dd>' + esc(item.name) +
      ' <span class="muted">' + esc(loc) + '</span></dd></div>' +
      '<div class="drow"><dt>' + esc(t('bk.restore_target')) + '</dt><dd><select class="input" id="restoreTarget" style="height:36px">' +
      partOptions(defaultPart) + '</select></dd></div>' +
      '<div class="drow"><dt>' + esc(t('common.size')) + '</dt><dd>' + esc(item.size ? Common.fmtBytes(item.size) : '—') + '</dd></div>' +
      '<div class="drow"><dt>' + esc(t('bk.restore_md5')) + '</dt><dd class="mono">' + esc(item.md5 || '—') + '</dd></div>';
    var body = '<p class="lead">' + esc(t('bk.restore_sub')) + '</p>' +
      '<dl class="dinfo">' + rows + '</dl>' +
      '<div class="conseq"><b>' + esc(t('bk.restore_conseq')) + '</b><span id="restoreConseqText">' +
      esc(t('bk.restore_conseq_text', { partition: defaultPart })) + '</span></div>' +
      '<div style="border:1px solid var(--border);background:var(--surface);padding:9px 11px;display:flex;flex-direction:column;gap:5px;font-size:12.5px;color:var(--muted);line-height:1.45">' +
      '<div><b style="color:var(--text)">' + esc(t('bk.restore_rules_title')) + '</b>：' + esc(t('bk.restore_rule1')) + '</div>' +
      '<div>' + esc(t('bk.restore_rule2')) + '</div><div>' + esc(t('bk.restore_rule3')) + '</div></div>';
    var lockNow = lockBusy();
    var ctrl = Common.confirmDialog({
      kicker: t('bk.restore_kicker'), title: t('bk.restore_title', { partition: defaultPart }),
      tone: 'accent', body: body, confirmText: t('bk.restore_btn'), confirmStyle: 'accent',
      busyText: t('common.busy'), dismissible: false,
      confirmDisabled: lockNow, confirmDisabledText: lockNow ? lockReason() : '',
      onConfirm: function (c) {
        var selEl = c.el('#restoreTarget');
        var part = selEl ? selEl.value : defaultPart;
        if (['boot', 'recovery', 'system'].indexOf(part) < 0) { c.setError(t('err.bad-target')); return; }
        if (part === 'system') {
          c.close();
          openRestoreDanger(item, part);
          return;
        }
        return doRestore(item, part, false).then(function () { c.close(); });
      }
    });
    var sel = ctrl.el('#restoreTarget');
    if (sel) {
      sel.addEventListener('change', function () {
        var p = sel.value;
        var h = ctrl.dialog.querySelector('h2');
        if (h) h.textContent = t('bk.restore_title', { partition: p });
        var ct = ctrl.el('#restoreConseqText');
        if (ct) ct.textContent = t('bk.restore_conseq_text', { partition: p });
      });
    }
  }
  function openRestoreDanger(item, part) {
    var rows = Common.infoRows([
      [t('bk.restore_backup'), esc(item.name)],
      [t('bk.restore_target'), '<span class="mono">system</span>'],
      [t('common.size'), esc(item.size ? Common.fmtBytes(item.size) : '—')],
      [t('bk.restore_md5'), '<span class="mono">' + esc(item.md5 || '—') + '</span>']
    ]);
    var body = '<p class="lead">' + esc(t('bk.restore_sub')) + '</p>' + rows;
    Common.dangerConfirm({
      kicker: t('bk.restore_danger_kicker'), title: t('bk.restore_danger_title'),
      body: body, ackText: t('bk.restore_danger_ack'), holdText: t('bk.restore_danger_hold'),
      busyText: t('common.busy'),
      onConfirm: function (ctrl) {
        return doRestore(item, part, true).then(function () { ctrl.close(); });
      }
    });
  }
  function doRestore(item, partition, dangerAck) {
    var body = { partition: partition, confirm: true };
    if (dangerAck) body.danger_ack = true;
    return API.post('/api/backups/' + encodeURIComponent(item.name) + '/restore', body).then(function (res) {
      recent = []; recentKeys = {};
      resultObj = null; rsStatus = null; bkStatus = null;
      offer = null; renderOffer();
      stopBkPolling();
      op = {
        kind: 'restore', name: (res && res.name) || item.name,
        partition: (res && res.partition) || partition,
        total: Number((res && res.total) || item.size || 0),
        size: Number(item.size || (res && res.total) || 0),
        md5: item.md5 || '', stock: !!item.stock,
        startedAt: Date.now(), owner: (res && res.owner) || 'web',
        opid: (res && res.opid) || ''
      };
      renderRestoreProgress({
        state: 'running', percent: 0, written: 0, total: op.total, speed: 0,
        name: op.name, partition: op.partition
      });
      showStage('progress');
      startRestorePolling();
      Common.refreshStatus();
      return res;
    });
  }

  /* ---------- progress helpers ---------- */
  function addRecent(text, cls, key) {
    if (key) {
      if (recentKeys[key]) return;
      recentKeys[key] = 1;
    }
    recent.push({ time: Common.fmtTime(Date.now()), text: text, cls: cls || '' });
    if (recent.length > 40) recent.shift();
  }
  function renderRecentLines(el, arr) {
    if (!el) return;
    var list = (arr || []).slice(-6);
    if (!list.length) { el.innerHTML = ''; return; }
    el.innerHTML = list.map(function (r) {
      return '<div class="recent-line"><span class="t">' + esc(r.time || '') + '</span>' +
        '<span class="' + esc(r.cls || '') + '">' + esc(r.text || '') + '</span></div>';
    }).join('');
    el.scrollTop = el.scrollHeight;
  }
  function stepsHtml(arr) {
    return arr.map(function (s, i) {
      var ic = s.cls === 'done' ? '✓' : (s.cls === 'now' ? '■' : String(i + 1));
      return '<div class="vstep ' + s.cls + '"><span class="ic">' + esc(ic) + '</span>' + esc(s.text) + '</div>';
    }).join('');
  }
  function renderBackupSteps(d) {
    var raw = d.state || 'running';
    var st = raw === 'offer' ? 'running' : raw;
    var part = (op && op.partition) || d.partition || '—';
    var kind = (op && op.kind) || 'cache';
    var s2txt = kind === 'stream' ? t('bk.step2_stream', { part: part }) : t('bk.step2_cache', { part: part });
    var s3txt = kind === 'stream' ? t('bk.step3_stream') : t('bk.step3_cache');
    var s1 = (st === 'running' || st === 'verifying' || st === 'done')
      ? { cls: 'done', text: t('bk.step1', { part: part }) }
      : { cls: 'now', text: t('bk.step1', { part: part }) };
    var s2 = st === 'running' ? { cls: 'now', text: s2txt }
      : ((st === 'verifying' || st === 'done') ? { cls: 'done', text: s2txt } : { cls: 'pending', text: s2txt });
    var s3 = st === 'verifying' ? { cls: 'now', text: s3txt }
      : (st === 'done' ? { cls: 'done', text: s3txt } : { cls: 'pending', text: s3txt });
    var s4 = st === 'done' ? { cls: 'done', text: t('bk.step4') } : { cls: 'pending', text: t('bk.step4') };
    $('bkProgSteps').innerHTML = stepsHtml([s1, s2, s3, s4]);
  }
  function renderRestoreSteps(d) {
    var st = d.state || 'running';
    var part = (op && op.partition) || d.partition || '—';
    var size = (op && op.size) || (op && op.total) || d.total || 0;
    var s1txt = t('bk.restore_step1', { size: size ? Common.fmtBytes(size) : '—' });
    var s2txt = t('bk.restore_step2', { partition: part });
    var s1 = st === 'precheck' ? { cls: 'now', text: s1txt }
      : { cls: (st === 'running' || st === 'verifying' || st === 'done') ? 'done' : 'pending', text: s1txt };
    var s2 = st === 'running' ? { cls: 'now', text: s2txt }
      : ((st === 'verifying' || st === 'done') ? { cls: 'done', text: s2txt } : { cls: 'pending', text: s2txt });
    var s3 = st === 'verifying' ? { cls: 'now', text: t('bk.restore_step3') }
      : (st === 'done' ? { cls: 'done', text: t('bk.restore_step3') } : { cls: 'pending', text: t('bk.restore_step3') });
    var s4 = st === 'done' ? { cls: 'done', text: t('bk.restore_step4') } : { cls: 'pending', text: t('bk.restore_step4') };
    $('bkProgSteps').innerHTML = stepsHtml([s1, s2, s3, s4]);
  }
  function bkOpOwner() {
    if (op && op.owner) return op.owner;
    if (bkStatus && bkStatus.owner) return bkStatus.owner;
    var li = Common.lockInfo(state || {});
    return li.owner || '';
  }
  function rsOpOwner() {
    if (op && op.owner) return op.owner;
    if (rsStatus && rsStatus.owner) return rsStatus.owner;
    var li = Common.lockInfo(state || {});
    return li.owner || '';
  }
  function canCancelOp() {
    if (!op) return false;
    if (op.kind === 'restore') {
      var ro = rsOpOwner();
      return ro === 'web' || (!ro && op.owner === 'web');
    }
    if (op.kind === 'stream') {
      if (op.fromOffer) return true;
      var bo = bkOpOwner();
      return bo === 'web' || !bo;
    }
    var bo2 = bkOpOwner();
    return bo2 === 'web' || !bo2;
  }
  function setCancelButton() {
    var btn = $('bkCancelBtn');
    if (!btn) return;
    var isRestore = op && op.kind === 'restore';
    btn.textContent = isRestore ? t('bk.restore_cancel_btn') : t('bk.cancel_btn');
    var ok = !!op && canCancelOp();
    btn.disabled = !ok;
    if (!ok) btn.title = isRestore ? t('bk.restore_cancel_device') : t('bk.cancel_device');
    else btn.removeAttribute('title');
  }

  function noteBackupProgress(kind, d, st, pct, w, tot, part) {
    if (st === 'running' || st === 'offer') {
      if (kind === 'stream') {
        addRecent(t('bk.log_begin_stream', {
          part: part, w: Common.fmtBytes(w), t: Common.fmtBytes(tot)
        }) + ' · ' + pct + '%', '', 'run|' + pct + '|' + part);
      } else {
        addRecent(t('bk.log_begin_cache', {
          part: part, w: Common.fmtBytes(w), t: Common.fmtBytes(tot)
        }) + ' · ' + pct + '%', '', 'run|' + pct + '|' + part);
      }
      addRecent(t('bk.log_keep'), '', 'keep');
    } else if (st === 'verifying') {
      addRecent(t('bk.step3_cache'), 'ok', 'verify');
    }
  }
  function renderBackupProgress(d) {
    d = d || {};
    var kind = (op && op.kind) || 'cache';
    var st = d.state || (op && op.state) || 'running';
    var part = (op && op.partition) || d.partition || '—';
    var total = Number(d.total || (op && op.total) || 0);
    var pct = Math.min(100, Math.max(0, Number(d.percent || 0)));
    if (st === 'done') pct = 100;
    $('bkProgTitle').textContent = kind === 'stream'
      ? t('bk.progress_stream_title', { part: part })
      : t('bk.progress_cache_title', { part: part });
    $('bkProgBadgeText').textContent = kind === 'stream' ? t('bk.badge_stream') : t('bk.badge_cache');
    $('bkProgPct').textContent = Math.round(pct) + '%';
    $('bkProgBar').style.width = pct + '%';
    $('bkProgSub').textContent = t('bk.progress_sub', {
      part: part, dest: kind === 'stream' ? t('bk.dest_stream_short') : t('bk.dest_cache_short')
    }) + ((op && op.name) ? ' · ' + op.name : '');
    $('bkStatWritten').textContent = Common.fmtBytes(d.written || 0) + ' / ' + (total ? Common.fmtBytes(total) : '—');
    $('bkStatSpeed').textContent = fmtSpeed(d.speed);
    $('bkStatEta').textContent = fmtEta(d, total);
    $('bkStatWrittenLbl').textContent = t('bk.written_backup');
    $('bkZeroBox').classList.toggle('hidden', kind !== 'stream');
    renderBackupSteps(d);
    $('bkLockBanner').textContent = t('bk.lock_banner');
    noteBackupProgress(kind, d, st, Math.round(pct), Number(d.written || 0), total, part);
    renderRecentLines($('bkProgRecent'), recent);
    setCancelButton();
    var rows = [];
    if (kind === 'stream') {
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_web_b')) + '</b>：' + esc(t('bk.sync_web_stream')) + '</div></div>');
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_device_b')) + '</b>：' + esc(t('bk.sync_device')) + '</div></div>');
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_state_b')) + '</b>：' + esc(t('bk.sync_state_stream')) + '</div></div>');
      rows.push('<div class="row"><span class="dotg"></span><div>' + esc(t('bk.sync_zero')) + '</div></div>');
    } else {
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_web_b')) + '</b>：' + esc(t('bk.sync_web_cache')) + '</div></div>');
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_device_b')) + '</b>：' + esc(t('bk.sync_device')) + '</div></div>');
      rows.push('<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_state_b')) + '</b>：' + esc(t('bk.sync_state_cache')) + '</div></div>');
    }
    $('bkProgSync').innerHTML = rows.join('');
  }
  function renderRestoreProgress(d) {
    d = d || {};
    var st = d.state || 'running';
    var part = (op && op.partition) || d.partition || '—';
    var name = (op && op.name) || d.name || '—';
    var total = Number(d.total || (op && op.total) || 0);
    var pct = Math.min(100, Math.max(0, Number(d.percent || 0)));
    if (st === 'done') pct = 100;
    $('bkProgTitle').textContent = t('bk.restore_progress_title', { partition: part });
    $('bkProgBadgeText').textContent = t('flash.badge_web');
    $('bkProgPct').textContent = Math.round(pct) + '%';
    $('bkProgBar').style.width = pct + '%';
    $('bkProgSub').textContent = t('bk.restore_sub_progress', { name: name, partition: part });
    $('bkStatWritten').textContent = Common.fmtBytes(d.written || 0) + ' / ' + (total ? Common.fmtBytes(total) : '—');
    $('bkStatSpeed').textContent = fmtSpeed(d.speed);
    $('bkStatEta').textContent = fmtEta(d, total);
    $('bkStatWrittenLbl').textContent = t('flash.written_total');
    $('bkZeroBox').classList.add('hidden');
    renderRestoreSteps(d);
    $('bkLockBanner').textContent = t('bk.restore_lock_banner');
    if (st === 'running' || st === 'precheck' || st === 'verifying') {
      if (st !== 'verifying') {
        addRecent(t('bk.restore_log_check'), 'ok', 'check');
        addRecent(t('bk.restore_log_write', {
          partition: part, w: Common.fmtBytes(d.written || 0), t: Common.fmtBytes(total)
        }) + ' · ' + Math.round(pct) + '%', '', 'runn|' + pct + '|' + part);
      } else {
        addRecent(t('bk.restore_log_check'), 'ok', 'check');
        addRecent(t('bk.restore_log_write', {
          partition: part, w: Common.fmtBytes(total), t: Common.fmtBytes(total)
        }), '', 'runfull');
      }
      addRecent(t('bk.restore_log_keep'), '', 'keep');
    }
    renderRecentLines($('bkProgRecent'), recent);
    setCancelButton();
    var srcDesc = op && op.stock ? t('bk.restore_device_stock') : t('bk.restore_src_device');
    $('bkProgSync').innerHTML =
      '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.restore_row_backup')) + '</b>：' +
        esc(t('bk.restore_source', { name: name, desc: srcDesc })) + '</div></div>' +
      '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.restore_target')) + '</b>：<span class="mono">' + esc(part) + '</span></div></div>' +
      '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.restore_md5')) + '</b>：<span class="mono">' + esc((op && op.md5) || d.md5 || '—') + '</span></div></div>' +
      '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.sync_state_b')) + '</b>：' + esc(t('bk.restore_sync_state')) + '</div></div>';
  }

  /* ---------- polling / status handlers ---------- */
  function stopBkPolling() {
    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  }
  function pollBk() {
    if (pollBusy) return;
    pollBusy = true;
    API.get('/api/backup/status').then(function (d) {
      pollBusy = false;
      if (d) handleBkStatus(d);
    }, function (err) {
      pollBusy = false;
      if (err && err.status === 401) return;
    });
  }
  function startBkPolling() {
    stopBkPolling();
    pollBk();
    pollTimer = setInterval(pollBk, 800);
  }
  function pollRs() {
    if (pollBusy) return;
    pollBusy = true;
    API.get('/api/restore/status').then(function (d) {
      pollBusy = false;
      if (d) handleRestoreStatus(d);
    }, function (err) {
      pollBusy = false;
      if (err && err.status === 401) return;
    });
  }
  function startRestorePolling() {
    stopBkPolling();
    pollRs();
    pollTimer = setInterval(pollRs, 800);
  }
  function handleBkStatus(d) {
    if (!d) return;
    bkStatus = d;
    var st = d.state || 'idle';
    if (!op) {
      if (st === 'offer' && d.download_url) {
        var prev = offer;
        offer = offerFrom(d);
        if (offer.expires_at === undefined || offer.expires_at === null || offer.expires_at === '') {
          offer.localDeadline = (Number(d.expires_in || 0) > 0)
            ? Date.now() + Number(d.expires_in) * 1000
            : (prev && prev.localDeadline) || 0;
        }
        if (!pollTimer) startBkPolling();
        renderOffer();
        return;
      }
      if (offer && (st === 'idle' || isTerminal(st))) {
        offer = null;
        renderOffer();
      }
      if (st === 'idle' && !offer) {
        stopBkPolling();
        if (!resultObj && stage !== 'main') { showStage('main'); renderBackups(); renderOrig(); renderParts(); }
        return;
      }
      if (stage === 'locked' && (st === 'running' || st === 'verifying')) {
        var li = Common.lockInfo(state || {});
        renderLocked(li, d, (state && state.restore) || {}, (state && state.flash) || {});
      }
      return;
    }
    if (op.kind === 'restore') return;
    if (d.partition) op.partition = d.partition;
    if (d.name) op.name = d.name;
    if (d.total) op.total = Number(d.total);
    if (d.md5) op.md5 = d.md5;
    if (d.owner) op.owner = d.owner;
    if (st === 'offer' || st === 'running' || st === 'verifying') {
      op.state = st;
      renderBackupProgress(d);
      if (stage !== 'progress') showStage('progress');
      return;
    }
    if (st === 'done' || st === 'error' || st === 'cancelled') {
      stopBkPolling();
      finalizeBackup(d);
      return;
    }
    if (st === 'idle') {
      op.state = 'error';
      stopBkPolling();
      finalizeBackup(Object.assign({}, d, { state: 'error', error: d.error || 'io-error' }));
    }
  }
  function handleRestoreStatus(d) {
    if (!d) return;
    rsStatus = d;
    var st = d.state || 'idle';
    if (st === 'idle') {
      if (op && op.kind === 'restore') {
        op.state = 'error';
        stopBkPolling();
        finalizeRestore(Object.assign({}, d, { state: 'error', error: d.error || 'io-error' }));
      }
      return;
    }
    if (!op || op.kind !== 'restore') return;
    if (d.partition) op.partition = d.partition;
    if (d.name) op.name = d.name;
    if (d.total) op.total = Number(d.total);
    if (d.md5 && !op.md5) op.md5 = d.md5;
    if (d.owner) op.owner = d.owner;
    op.state = st;
    if (activeRestoreState(st)) {
      renderRestoreProgress(d);
      if (stage !== 'progress') showStage('progress');
      return;
    }
    if (isTerminal(st)) {
      stopBkPolling();
      finalizeRestore(d);
    }
  }
  function finalizeBackup(d) {
    if (!op) return;
    var st = d.state;
    var ok = st === 'done';
    var cancel = st === 'cancelled';
    var kind = op.kind;
    var part = d.partition || op.partition;
    var name = d.name || op.name;
    var total = Number(d.total || op.total || op.size || 0);
    var md5 = d.md5 || op.md5 || '';
    var errTok = d.error || '';
    var reason = st === 'error' ? (API.tokenText(errTok) || d.message || t('bk.err_generic')) : '';
    if (ok) addRecent(kind === 'stream' ? t('bk.log_done_stream') : t('bk.log_done_cache'), 'ok', 'final');
    else if (cancel) addRecent(t('bk.log_cancel'), '', 'final');
    else addRecent(t('bk.log_error', { reason: reason }), 'err', 'final');
    if (kind === 'stream' && (cancel || st === 'error')) stopStreamDownload();
    var res = {
      category: 'backup', kind: kind,
      status: ok ? 'ok' : (cancel ? 'cancelled' : 'fail'),
      partition: part, name: name, size: total, md5: md5,
      error: errTok, reason: reason, message: d.message || '',
      duration: op.startedAt ? Math.max(0, (Date.now() - op.startedAt) / 1000) : 0,
      finishedAt: Date.now(), recent: recent.slice(), fromOffer: !!op.fromOffer
    };
    op = null; bkStatus = null;
    stopBkPolling();
    showResult(res);
    showStage('result');
    fetchBackups(false);
    Common.refreshStatus();
  }
  function finalizeRestore(d) {
    if (!op) return;
    var st = d.state || 'error';
    var imgMd5 = op.md5 || d.md5 || '';
    var verify = d.verify_md5 || '';
    var badVerify = st === 'done' && (d.error === 'verify-failed' || (verify && imgMd5 && verify !== imgMd5));
    var ok = st === 'done' && !badVerify;
    var cancel = st === 'cancelled';
    var errTok = badVerify ? 'verify-failed' : (d.error || '');
    var reason = '';
    if (!ok && !cancel) reason = (errTok && (API.tokenText(errTok) || t('flash.fail_generic'))) || d.message || t('bk.err_generic');
    if (ok) addRecent(t('bk.restore_log_done'), 'ok', 'final');
    else if (cancel) addRecent(t('bk.restore_log_cancel'), '', 'final');
    else addRecent(t('bk.restore_log_error', { reason: reason }), 'err', 'final');
    var res = {
      category: 'restore', status: ok ? 'ok' : (cancel ? 'cancelled' : 'fail'),
      name: op.name || d.name || '', partition: op.partition || d.partition || '',
      size: Number(d.total || op.total || op.size || 0),
      md5: imgMd5, verifyMd5: verify, stock: !!op.stock,
      error: errTok, reason: reason,
      duration: op.startedAt ? Math.max(0, (Date.now() - op.startedAt) / 1000) : 0,
      finishedAt: Date.now(), recent: recent.slice()
    };
    op = null; rsStatus = null;
    stopBkPolling();
    showResult(res);
    showStage('result');
    fetchBackups(false);
    Common.refreshStatus();
  }

  /* ---------- stage / locked / result ---------- */
  function showStage(name) {
    stage = name;
    var map = { main: 'bkMain', progress: 'bkProgress', result: 'bkResult', locked: 'bkLocked' };
    Object.keys(map).forEach(function (k) {
      var el = $(map[k]);
      if (el) el.classList.toggle('active', k === name);
    });
  }
  function renderLocked(li, bk, rs, fl) {
    li = li || {};
    bk = bk || {}; rs = rs || {}; fl = fl || {};
    var st = li.state || '';
    var title = t('bk.device_other_title');
    var pct = Number(li.percent || 0);
    var sub = Common.lockDetail(state || {}) || t('bk.locked_sub');
    if (st === 'backup' || st === 'backup-stream') {
      title = st === 'backup-stream'
        ? t('bk.device_stream_title', { part: bk.partition || '—' })
        : t('bk.device_backup_title', { part: bk.partition || '—' });
      pct = Number(bk.percent || pct);
      if (bk.partition) {
        sub = t('bk.progress_sub', {
          part: bk.partition,
          dest: st === 'backup-stream' ? t('bk.dest_stream_short') : t('bk.dest_cache_short')
        }) + (bk.name ? ' · ' + bk.name : '');
      }
    } else if (st === 'restore') {
      title = t('bk.device_restore_title', { part: rs.partition || '—' });
      pct = Number(rs.percent || pct);
      if (rs.partition) sub = t('bk.restore_sub_progress', { name: rs.name || '—', partition: rs.partition });
    } else if (st === 'flash') {
      title = (fl.target && fl.image)
        ? t('flash.device_title', { target: fl.target })
        : t('flash.device_other_title');
      pct = Number(fl.percent || pct);
      if (fl.image && fl.target) {
        sub = t('flash.progress_sub', {
          image: fl.image, target: fl.target,
          mode: fl.dryrun ? t('flash.mode_dry_short') : t('flash.mode_real_short')
        });
      }
    }
    pct = Math.min(100, Math.max(0, pct));
    $('bkLockTitle').textContent = title;
    $('bkLockPct').textContent = Math.round(pct) + '%';
    $('bkLockBar').style.width = pct + '%';
    $('bkLockSub').textContent = sub;
    $('bkLockBanner2').textContent = lockReason() + '。' + t('bk.locked_hint');
    $('bkLockSync').innerHTML =
      '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.lock_row_op')) + '</b>：' + esc(title) + '</div></div>' +
      '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.lock_row_state')) + '</b>：' + esc(t('bk.lock_row_state_val')) + '</div></div>' +
      '<div class="row"><span class="dotg"></span><div>' + esc(t('bk.locked_hint')) + '</div></div>';
  }
  function failNextHint(tok) {
    if (tok === 'verify-failed') return t('bk.fail_next_verify');
    if (tok === 'no-space') return t('bk.fail_next_space');
    if (tok === 'client-abort') return t('bk.fail_next_retry');
    return t('bk.fail_next_default');
  }
  function showResult(r) {
    var head = $('bkResHead'), lines = $('bkResLines'), sum = $('bkResSummary'), acts = $('bkResActions');
    if (!head) return;
    var isRestore = r.category === 'restore';
    var ok = r.status === 'ok';
    var cancel = r.status === 'cancelled';
    var iconOk = '<svg width="28" height="28" viewBox="0 0 48 48" fill="none" stroke="currentColor" stroke-width="4"><path d="M8 24l12 12L40 12"/></svg>';
    if (ok) {
      var titleOk = isRestore ? t('bk.res_restore_ok_title') : t('bk.res_backup_ok_title');
      var subOk = isRestore
        ? t('bk.res_restore_ok_sub', { name: r.name || '—', part: r.partition || '—' })
        : t(r.kind === 'stream' ? 'bk.res_backup_stream_ok_sub' : 'bk.res_backup_cache_ok_sub', {
          part: r.partition || '—', name: r.name || '—'
        });
      head.innerHTML = '<span class="big-ok">' + iconOk + '</span><div><h2>' + esc(titleOk) +
        '</h2><p>' + esc(subOk) + '</p></div>';
    } else if (cancel) {
      head.innerHTML = '<span class="big-bad">!</span><div><h2>' +
        esc(isRestore ? t('bk.res_restore_cancel_title') : t('bk.res_cancel_title')) +
        '</h2><p>' + esc(isRestore ? t('bk.res_restore_cancel_sub') : t('bk.res_cancel_sub')) + '</p></div>';
    } else {
      head.innerHTML = '<span class="big-bad danger">!</span><div><h2>' +
        esc(isRestore ? t('bk.res_restore_fail_title') : t('bk.res_fail_title')) +
        '</h2><p>' + esc(t('bk.res_fail_sub', { reason: r.reason || t('bk.err_generic') })) + '</p></div>';
    }
    function line(k, v, mono) {
      return '<div class="res-line"><span class="k">' + esc(k) + '</span><span class="v' +
        (mono ? ' mono' : '') + '">' + v + '</span></div>';
    }
    var h = '';
    if (isRestore) {
      h += line(t('bk.res_row_backup'), esc(r.name || '—'));
      h += line(t('bk.res_row_target'), '<span class="mono">' + esc(r.partition || '—') + '</span>' +
        (r.stock ? ' · ' + esc(t('bk.tag_stock')) : ''));
      h += line(t('common.size'), esc(r.size ? Common.fmtBytes(r.size) : '—'));
      h += line(t('common.md5'), esc(r.md5 || '—'), true);
      if (ok) {
        h += line(t('bk.res_row_verify'), '<span class="ok-text">' +
          (r.verifyMd5 ? esc(t('bk.res_verify_ok_md5')) : esc(t('bk.res_verify_ok'))) + '</span>');
        h += line(t('bk.res_row_dur'), esc(t('bk.dur_sec', { n: (r.duration || 0).toFixed(1) })));
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      } else if (cancel) {
        h += line(t('bk.res_row_state'), '<span class="warn-text">' + esc(t('bk.res_restore_cancel_title')) + '</span>');
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      } else {
        h += line(t('bk.res_row_error'), '<span class="danger-text">' + esc(r.reason || t('bk.err_generic')) + '</span>');
        h += line(t('bk.res_row_next'), esc(failNextHint(r.error)));
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      }
    } else {
      h += line(t('bk.res_row_part'), '<span class="mono">' + esc(r.partition || '—') + '</span>');
      h += line(t('bk.res_row_dest'), esc(r.kind === 'stream' ? t('bk.dest_stream_short') : t('bk.dest_cache_short')));
      h += line(t('bk.res_row_file'), esc(r.name || '—'));
      h += line(t('common.size'), esc(r.size ? Common.fmtBytes(r.size) : '—'));
      h += line(t('common.md5'), esc(r.md5 || '—'), true);
      if (ok) {
        h += line(t('bk.res_row_dur'), esc(t('bk.dur_sec', { n: (r.duration || 0).toFixed(1) })));
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      } else if (cancel) {
        h += line(t('bk.res_row_state'), '<span class="warn-text">' + esc(t('bk.res_cancel_title')) + '</span>');
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      } else {
        h += line(t('bk.res_row_error'), '<span class="danger-text">' + esc(r.reason || t('bk.err_generic')) + '</span>');
        h += line(t('bk.res_row_next'), esc(failNextHint(r.error)));
        h += line(t('bk.res_row_done_time'), esc(fmtDateTime(r.finishedAt)));
      }
    }
    lines.innerHTML = h;
    var zero = $('bkResZero');
    if (zero) {
      zero.classList.toggle('hidden', !(ok && !isRestore && r.kind === 'stream'));
      zero.textContent = t('bk.res_stream_zero');
    }
    renderRecentLines($('bkResRecent'), r.recent || []);

    var sh = '';
    if (isRestore) {
      if (ok) {
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.restore_target')) + '</b>：' +
          '<span class="mono">' + esc(r.partition || '—') + '</span></div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_restore_sum_ok')) + '</b>：' +
          esc(t('bk.res_restore_sum_ok_detail', { name: r.name || '—' })) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_next_title')) + '</b>：' +
          esc(t('bk.res_restore_next')) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div>' + esc(t('bk.res_restore_device_note')) + '</div></div>';
      } else if (cancel) {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_restore_cancel_title')) + '</b></div></div>';
        sh += '<div class="row"><span class="dotw"></span><div>' + esc(t('bk.res_restore_cancel_sub')) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_next_title')) + '</b>：' +
          esc(t('bk.fail_next_default')) + '</div></div>';
      } else {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_restore_fail_title')) + '</b>：' +
          esc(r.reason || t('bk.err_generic')) + '</div></div>';
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_row_next')) + '</b>：' +
          esc(failNextHint(r.error)) + '</div></div>';
      }
    } else {
      if (ok) {
        if (r.kind === 'stream') {
          sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_sum_stream')) + '</b>：' +
            esc(t('bk.res_sum_stream_detail', { name: r.name || '—' })) + '</div></div>';
          sh += '<div class="row"><span class="dotg"></span><div>' + esc(t('bk.res_sum_stream_zero')) + '</div></div>';
        } else {
          sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_sum_cache')) + '</b>：' +
            esc(t('bk.res_sum_cache_detail', { name: r.name || '—' })) + '</div></div>';
        }
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('common.md5')) + '</b>：<span class="mono">' +
          esc(r.md5 || '—') + '</span></div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_next_title')) + '</b>：' +
          esc(t('bk.res_backup_next')) + '</div></div>';
      } else if (cancel) {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_cancel_title')) + '</b></div></div>';
        sh += '<div class="row"><span class="dotw"></span><div>' + esc(t('bk.res_cancel_sub')) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('bk.res_next_title')) + '</b>：' +
          esc(t('bk.fail_next_retry')) + '</div></div>';
      } else {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_fail_title')) + '</b>：' +
          esc(r.reason || t('bk.err_generic')) + '</div></div>';
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('bk.res_row_next')) + '</b>：' +
          esc(failNextHint(r.error)) + '</div></div>';
      }
    }
    sum.innerHTML = sh;

    var ah = '';
    if (ok && isRestore) {
      ah += '<button type="button" class="btn" data-act="continue">' + esc(t('bk.res_back_list')) + '</button>' +
        '<button type="button" class="btn" data-act="logs">' + esc(t('flash.result_logs')) + '</button>' +
        '<button type="button" class="btn btn-accent" data-act="reboot">' + esc(t('flash.result_reboot')) + '</button>';
    } else if (ok) {
      ah += '<button type="button" class="btn" data-act="continue">' + esc(t('bk.res_continue')) + '</button>' +
        '<button type="button" class="btn" data-act="logs">' + esc(t('flash.result_logs')) + '</button>';
    } else {
      ah += '<button type="button" class="btn btn-accent" data-act="continue">' + esc(t('flash.result_retry')) + '</button>' +
        '<button type="button" class="btn" data-act="logs">' + esc(t('flash.result_logs')) + '</button>';
    }
    acts.innerHTML = ah;
  }

  /* ---------- status / recovery ---------- */
  function resumeOwnBackup(bk, li) {
    recent = []; recentKeys = {};
    resultObj = null;
    op = {
      kind: li.state === 'backup-stream' ? 'stream' : 'cache',
      partition: bk.partition || '', name: bk.name || '',
      total: Number(bk.total || 0), size: Number(bk.total || 0),
      md5: bk.md5 || '', stock: false, startedAt: Date.now(),
      owner: 'web', opid: bk.opid || '', fromOffer: false, download_url: bk.download_url || ''
    };
    bkStatus = bk;
    renderBackupProgress(bk);
    showStage('progress');
    if (!pollTimer) startBkPolling();
  }
  function resumeOwnRestore(rs) {
    recent = []; recentKeys = {};
    resultObj = null;
    op = {
      kind: 'restore', name: rs.name || '', partition: rs.partition || '',
      total: Number(rs.total || 0), size: Number(rs.total || 0),
      md5: rs.md5 || '', stock: false, startedAt: Date.now(),
      owner: 'web', opid: rs.opid || ''
    };
    rsStatus = rs;
    renderRestoreProgress(rs);
    showStage('progress');
    if (!pollTimer) startRestorePolling();
  }
  function onStatus(st) {
    state = st;
    renderSpace();
    var li = Common.lockInfo(st);
    var sig = [li.busy, li.owner, li.state, li.op, dest].join('|');
    if (sig !== lockSig) {
      lockSig = sig;
      renderParts();
      renderBackups();
      renderOrig();
    }
    var bk = st.backup || {};
    var rs = st.restore || {};
    var fl = st.flash || {};

    if (!op) {
      if (li.state === 'backup-stream' && bk.state === 'offer' && bk.download_url) {
        handleBkStatus(bk);
      } else if (offer && (li.idle || bk.state !== 'offer')) {
        offer = null;
        renderOffer();
      } else if (li.busy && (li.state === 'backup' || li.state === 'backup-stream')) {
        if (bk.state === 'offer' && bk.download_url) {
          handleBkStatus(bk);
        } else if (li.isWeb && activeBackupState(bk.state)) {
          resumeOwnBackup(bk, li);
        } else if (!li.isWeb && activeBackupState(bk.state)) {
          renderLocked(li, bk, rs, fl);
          showStage('locked');
        } else if (stage === 'locked') {
          renderLocked(li, bk, rs, fl);
        }
      } else if (li.busy && li.state === 'restore') {
        if (li.isWeb && activeRestoreState(rs.state)) {
          resumeOwnRestore(rs);
        } else if (!li.isWeb && activeRestoreState(rs.state)) {
          renderLocked(li, bk, rs, fl);
          showStage('locked');
        } else if (stage === 'locked') {
          renderLocked(li, bk, rs, fl);
        }
      } else if (li.busy && li.state === 'flash') {
        renderLocked(li, bk, rs, fl);
        showStage('locked');
      } else if (li.busy) {
        renderLocked(li, bk, rs, fl);
        showStage('locked');
      } else if (stage === 'locked') {
        showStage('main');
        renderParts(); renderBackups(); renderOrig();
      } else if (stage === 'progress' && !pollTimer) {
        showStage('main');
        renderParts(); renderBackups(); renderOrig();
      }
    }
    if (st.storage && lastBkCount !== null &&
        Number(st.storage.backups_count || 0) !== lastBkCount) {
      fetchBackups(false);
    }
  }

  /* ---------- help / delete ---------- */
  function openBackupHelp() {
    var body = '<p class="lead">' + esc(t('bk.help_p1')) + '</p>' +
      '<p class="lead">' + esc(t('bk.help_p2')) + '</p>' +
      '<p class="lead">' + esc(t('bk.help_p3')) + '</p>' +
      '<p class="lead">' + esc(t('bk.help_p4')) + '</p>' +
      '<div class="chips"><span class="chip">' + esc(t('bk.dest_cache')) + '</span>' +
      '<span class="chip">' + esc(t('bk.dest_stream')) + '</span></div>' +
      '<p class="dnote">' + esc(t('bk.help_p5')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('bk.help_kicker'), title: t('bk.help_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }
  function openOrigHelp() {
    var body = '<p class="lead">' + esc(t('bk.orig_help_p1')) + '</p>' +
      '<p class="lead">' + esc(t('bk.orig_help_p2')) + '</p>' +
      '<p class="lead">' + esc(t('bk.orig_help_p3')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('bk.orig_title'), title: t('bk.orig_help_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }
  function openDeleteModal(item) {
    if (!item) return;
    var body = '<p class="lead">' + esc(t('bk.delete_sub')) + '</p>' +
      Common.infoRows([
        [t('bk.res_row_file'), esc(item.name)],
        [t('bk.res_row_part'), '<span class="mono">' + esc(item.partition || '—') + '</span>'],
        [t('common.size'), esc(item.size ? Common.fmtBytes(item.size) : '—')],
        [t('common.md5'), '<span class="mono">' + esc(item.md5 || '—') + '</span>']
      ]) +
      '<div class="conseq danger"><b>' + esc(t('bk.delete_conseq_title')) + '</b>' +
      esc(t('bk.delete_conseq', { name: item.name })) + '</div>';
    Common.confirmDialog({
      kicker: t('bk.delete_kicker'), title: t('bk.delete_title', { name: item.name }),
      tone: 'danger', body: body, confirmText: t('bk.delete_btn'),
      confirmStyle: 'danger', busyText: t('common.busy'), dismissible: false,
      confirmDisabled: lockBusy(), confirmDisabledText: lockBusy() ? lockReason() : '',
      onConfirm: function (ctrl) {
        return API.del('/api/backups/' + encodeURIComponent(item.name)).then(function () {
          ctrl.close();
          Common.toast(t('bk.deleted'), 'ok');
          fetchBackups(false);
          Common.refreshStatus();
        });
      }
    });
  }

  /* ---------- cancel ---------- */
  function cancelCurrent() {
    if (!op || !canCancelOp()) { Common.toast(t('bk.cancel_device')); return; }
    var isRestore = op.kind === 'restore';
    Common.confirmDialog({
      kicker: t('bk.cancel_confirm_kicker'),
      title: isRestore ? t('bk.restore_cancel_confirm_title') : t('bk.cancel_confirm_title'),
      tone: 'warn',
      body: '<div class="conseq warn">' + esc(isRestore ? t('bk.restore_cancel_confirm_text') : t('bk.cancel_confirm_text')) + '</div>',
      confirmText: isRestore ? t('bk.restore_cancel_btn') : t('bk.cancel_btn'),
      confirmStyle: 'danger', busyText: t('common.busy'), dismissible: false,
      onConfirm: function (ctrl) {
        var url = isRestore ? '/api/restore/cancel'
          : (op && op.kind === 'stream' ? '/api/backups/stream-cancel' : '/api/backup/cancel');
        return API.post(url, {}).then(function (d) {
          ctrl.close();
          if (isRestore) {
            var mr = Object.assign({}, rsStatus || {}, d || {}, { state: (d && d.state) || 'cancelled' });
            handleRestoreStatus(mr);
          } else {
            var mb = Object.assign({}, bkStatus || {}, d || {}, { state: (d && d.state) || 'cancelled' });
            handleBkStatus(mb);
          }
        }, function (err) {
          if (err && err.status === 409) {
            ctrl.close();
            if (isRestore) pollRs(); else pollBk();
            return;
          }
          if (err && err.status === 423) {
            ctrl.close();
            Common.toast(apiErrText(err), 'err');
            Common.refreshStatus();
            return;
          }
          throw err;
        });
      }
    });
  }

  /* ---------- init / events ---------- */
  Common.initShell({ page: 'backup', docTitleKey: 'bk.doc_title', onStatus: onStatus });
  I18N.onChange(function () {
    renderSpace();
    renderParts();
    renderBackups();
    renderOrig();
    renderOffer();
    if (stage === 'progress') {
      if (op && op.kind === 'restore') renderRestoreProgress(rsStatus || {});
      else if (bkStatus) renderBackupProgress(bkStatus);
      else if (op) renderBackupProgress({ state: op.state || 'running', percent: 0, total: op.total });
    }
    if (stage === 'locked') renderLocked(Common.lockInfo(state || {}), (state && state.backup) || {}, (state && state.restore) || {}, (state && state.flash) || {});
    if (resultObj) showResult(resultObj);
  });

  $('bkDestSeg').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-d]') : null;
    if (!b || b.disabled) return;
    if (lockBusy()) { Common.toast(lockReason()); return; }
    if (op && activeOp()) { Common.toast(t('bk.wait_current')); return; }
    var nd = b.getAttribute('data-d') === 'stream' ? 'stream' : 'cache';
    if (nd === dest) return;
    dest = nd;
    clearCreateError();
    renderParts();
  });
  $('partsList').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-act="backup"]') : null;
    if (!b || b.disabled) return;
    startBackup(b.getAttribute('data-part'));
  });
  $('bkRefreshBtn').addEventListener('click', function () { fetchBackups(true); });
  $('bkRows').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (!b || b.disabled) return;
    var name = b.getAttribute('data-name');
    var item = findBackup(name);
    if (!item) return;
    var act = b.getAttribute('data-act');
    if (act === 'download') {
      triggerDownload('/api/backups/' + encodeURIComponent(name) + '/download');
    } else if (act === 'restore') {
      if (lockBusy()) { Common.toast(lockReason()); return; }
      openRestoreModal(item);
    } else if (act === 'delete') {
      openDeleteModal(item);
    }
  });
  $('origBody').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (!b || b.disabled) return;
    var act = b.getAttribute('data-act');
    if (act === 'orig-restore') {
      if (lockBusy()) { Common.toast(lockReason()); return; }
      var si = stockInfo();
      var sz = si.size || (si.item && si.item.size) || 0;
      openRestoreModal({
        name: si.name || 'recovery-orig.img', partition: 'recovery',
        size: sz, md5: si.md5 || '', stock: true
      });
    } else if (act === 'orig-help') {
      openOrigHelp();
    }
  });
  $('offerAcceptBtn').addEventListener('click', acceptOffer);
  $('offerCancelBtn').addEventListener('click', cancelOffer);
  $('bkCancelBtn').addEventListener('click', cancelCurrent);
  $('bkHelpBtn').addEventListener('click', openBackupHelp);
  $('bkHelpBtn2').addEventListener('click', openBackupHelp);
  $('origHelpBtn').addEventListener('click', openOrigHelp);
  $('bkResActions').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (!b) return;
    var act = b.getAttribute('data-act');
    if (act === 'logs') { location.href = '/logs'; return; }
    if (act === 'reboot') { Common.openRebootConfirm(); return; }
    if (act === 'continue') {
      resultObj = null;
      op = null; bkStatus = null; rsStatus = null;
      stopBkPolling();
      showStage('main');
      renderParts(); renderBackups(); renderOrig(); renderSpace();
      fetchBackups(false);
      Common.refreshStatus();
    }
  });

  setInterval(function () {
    if (offer) renderOffer();
  }, 1000);

  renderSpace();
  renderParts();
  renderBackups();
  renderOrig();
  renderOffer();
  fetchBackups(false);
  if (Common.getState()) onStatus(Common.getState());
})();
