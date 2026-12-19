/* Nura Recovery Web - logs & diagnostics page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var LINE_LIMIT = 200;
  var REFRESH_MS = 1500;

  var activeTab = 'all';
  var overrideSource = '';
  var sources = [];
  var sourcesBusy = false;
  var fetchBusy = false;
  var dmesgBusy = false;
  var autoOn = true;
  var tick = 0;
  var currentLines = [];
  var currentText = '';
  var currentTotal = 0;
  var currentSourceId = 'netrec';
  var currentFiltered = false;
  var dmesgLines = [];
  var timer = null;

  var DEFAULTS = {
    netrec: '/tmp/netrec.log',
    gui: '/cache/nura-gui.log',
    ctl: '/tmp/netrec/netrec-ctl.log',
    web: '/tmp/netrec-web.log'
  };
  var TABS = {
    all: { source: 'netrec', filter: null },
    network: { source: 'netrec', filter: /wifi|wlan|dhcp|wpa|ssid|scan|network|ipv4|dns|gateway|802\.11/i },
    flash: { source: 'netrec', filter: /flash|image|write|verif|dryrun|cancel|target|刷写|镜像/i },
    backup: { source: 'netrec', filter: /backup|restore|recovery-orig|stream|备份|恢复/i },
    service: { source: 'ctl', filter: null },
    web: { source: 'web', filter: null }
  };
  var SOURCE_TAB = { netrec: 'all', ctl: 'service', web: 'web' };

  function $(id) { return document.getElementById(id); }
  function esc(s) { return Common.esc(s); }
  function apiErrText(err) { return API.errorText(err, { status: true }); }

  function triggerDownload(url) {
    var a = document.createElement('a');
    a.href = url;
    a.style.display = 'none';
    document.body.appendChild(a);
    try { a.click(); } catch (e) {}
    setTimeout(function () { if (a.parentNode) a.parentNode.removeChild(a); }, 500);
  }
  function stripCtl(s) {
    return String(s === undefined || s === null ? '' : s)
      .replace(/\x1b\[[0-9;?]*[ -\/]*[@-~]/g, '')
      .replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, '');
  }
  function classify(line) {
    if (/\b(error|fail|failed|failure|denied|refused|panic|fatal)\b/i.test(line) || /失败|错误|异常/.test(line)) return 'r';
    if (/\b(warn|warning|timeout|timed out|retry|retrying)\b/i.test(line) || /警告|超时/.test(line)) return 'w';
    if (/\b(ok|done|success|succeeded|ready|online|complete|completed|match|listening)\b/i.test(line) || /成功|完成|已连接/.test(line)) return 'g';
    return 'i';
  }
  function splitLines(text) {
    var s = String(text === undefined || text === null ? '' : text);
    if (!s) return [];
    var arr = s.split(/\r?\n/);
    if (arr.length && arr[arr.length - 1] === '') arr.pop();
    return arr;
  }

  /* ---------- safe line rendering ---------- */
  function renderLines(box, lines, opts) {
    if (!box) return;
    box.innerHTML = '';
    opts = opts || {};
    if (!lines || !lines.length) {
      var empty = document.createElement('div');
      empty.className = 'll';
      var es = document.createElement('span');
      es.className = 't';
      es.textContent = t(opts.emptyKey || 'logs.empty');
      empty.appendChild(es);
      box.appendChild(empty);
      return;
    }
    var frag = document.createDocumentFragment();
    lines.forEach(function (raw) {
      var line = stripCtl(raw);
      var div = document.createElement('div');
      div.className = 'll';
      var m = line.match(/^(\[[^\]]+\]\s*)([\s\S]*)$/);
      var ts = '', body = line;
      if (m) { ts = m[1]; body = m[2]; }
      if (ts) {
        var tsSpan = document.createElement('span');
        tsSpan.className = opts.tsClass || 't';
        tsSpan.textContent = ts;
        div.appendChild(tsSpan);
      }
      var bodySpan = document.createElement('span');
      bodySpan.className = opts.plain ? 'i' : classify(body || line);
      bodySpan.textContent = body;
      div.appendChild(bodySpan);
      frag.appendChild(div);
    });
    box.appendChild(frag);
    box.scrollTop = box.scrollHeight;
  }

  /* ---------- footer / tabs / sources ---------- */
  function sourcePath(id) {
    for (var i = 0; i < sources.length; i++) {
      if (sources[i].id === id && sources[i].path) return sources[i].path;
    }
    return DEFAULTS[id] || id;
  }
  function renderFoot() {
    var el = $('logFootInfo');
    if (!el) return;
    if (!currentLines.length && currentTotal === 0) {
      el.textContent = t('logs.loading');
      return;
    }
    var txt = t('logs.foot', {
      total: currentTotal, shown: currentLines.length, path: sourcePath(currentSourceId)
    });
    if (currentFiltered) txt += ' · ' + t('logs.foot_filtered');
    el.textContent = txt;
  }
  function updateTabUi() {
    Array.prototype.forEach.call(document.querySelectorAll('#logTabs .log-tab'), function (b) {
      var id = b.getAttribute('data-tab');
      b.classList.toggle('on', !overrideSource && id === activeTab);
      b.setAttribute('aria-selected', (!overrideSource && id === activeTab) ? 'true' : 'false');
    });
  }
  function updateAutoUi() {
    var tag = $('logAutoTag');
    if (tag) {
      tag.textContent = autoOn ? t('logs.auto_on') : t('logs.auto_off');
      tag.className = 'auto-tag' + (autoOn ? '' : ' paused');
    }
    var pb = $('logPauseBtn');
    if (pb) pb.textContent = autoOn ? t('logs.pause') : t('logs.resume');
    var cb = $('logAutoToggle');
    if (cb) cb.checked = autoOn;
  }
  function sourceDesc(id) {
    var key = 'logs.src_' + id;
    var s = t(key, null, '');
    return s && s !== key ? s : id;
  }
  function renderSources() {
    var box = $('srcList');
    if (!box) return;
    if (!sources.length) {
      box.innerHTML = '<div class="empty">' + esc(t('logs.sources_empty')) + '</div>';
      return;
    }
    var curId = currentSourceId;
    box.innerHTML = sources.map(function (s) {
      var meta = sourceDesc(s.id) + ' · ' + t('logs.src_lines', { n: Number(s.lines || 0) }) +
        ' · ' + Common.fmtBytes(Number(s.size || 0));
      return '<div class="src-row' + (s.id === curId ? ' sel' : '') + '" data-id="' + esc(s.id) + '">' +
        '<div class="tx"><div class="nm" title="' + esc(s.path || '') + '">' + esc(s.path || sourcePath(s.id)) + '</div>' +
        '<div class="meta">' + esc(meta) + '</div></div>' +
        '<button type="button" class="btn btn-sm" data-act="download" data-id="' + esc(s.id) + '">' +
          esc(t('logs.download')) + '</button>' +
      '</div>';
    }).join('');
  }
  function loadSources(manual) {
    if (sourcesBusy) return;
    sourcesBusy = true;
    API.get('/api/logs/sources').then(function (d) {
      sourcesBusy = false;
      sources = (d && d.sources) || [];
      renderSources();
      renderFoot();
    }, function (err) {
      sourcesBusy = false;
      if (err && err.status === 401) return;
      if (manual) Common.toast(apiErrText(err), 'err');
    });
  }

  /* ---------- logs ---------- */
  function resolveView() {
    if (overrideSource) {
      return { id: overrideSource, filter: null };
    }
    var cfg = TABS[activeTab] || TABS.all;
    return { id: cfg.source, filter: cfg.filter };
  }
  function loadLogs(manual) {
    if (fetchBusy) return;
    fetchBusy = true;
    var view = resolveView();
    API.get('/api/logs?source=' + encodeURIComponent(view.id) + '&lines=' + LINE_LIMIT).then(function (d) {
      fetchBusy = false;
      var text = (d && d.text) || '';
      var allLines = splitLines(text);
      var lines = view.filter ? allLines.filter(function (l) { return view.filter.test(stripCtl(l)); }) : allLines;
      var total = (d && typeof d.total === 'number') ? d.total : allLines.length;
      if (d && typeof d.lines === 'number' && d.lines > (d.total || 0)) total = d.lines;
      currentSourceId = view.id;
      currentFiltered = !!view.filter;
      currentText = text;
      currentLines = lines;
      currentTotal = total;
      var box = $('logBox');
      var stick = autoOn || !box || (box.scrollTop + box.clientHeight >= box.scrollHeight - 40);
      renderLines(box, lines, { emptyKey: view.filter ? 'logs.empty_filter' : 'logs.empty' });
      if (!stick && box) box.scrollTop = 0;
      renderFoot();
      renderSources();
      if (manual) Common.toast(t('common.refreshed'));
    }, function (err) {
      fetchBusy = false;
      if (err && err.status === 401) return;
      var msg = apiErrText(err);
      var info = $('logFootInfo');
      if (info) info.textContent = t('logs.load_error', { reason: msg });
      if (manual) Common.toast(msg, 'err');
    });
  }
  function selectSource(id) {
    if (SOURCE_TAB[id] !== undefined) {
      activeTab = SOURCE_TAB[id];
      overrideSource = '';
    } else {
      overrideSource = id;
    }
    updateTabUi();
    loadLogs(true);
  }

  /* ---------- dmesg ---------- */
  function loadDmesg(manual) {
    if (dmesgBusy) return;
    dmesgBusy = true;
    API.get('/api/dmesg?lines=40').then(function (d) {
      dmesgBusy = false;
      var arr = (d && Array.isArray(d.lines)) ? d.lines : splitLines((d && d.text) || '');
      dmesgLines = arr;
      renderLines($('dmesgBox'), dmesgLines, { emptyKey: 'logs.dmesg_empty', tsClass: 't' });
    }, function (err) {
      dmesgBusy = false;
      if (err && err.status === 401) return;
      var box = $('dmesgBox');
      if (box) {
        box.innerHTML = '';
        var div = document.createElement('div');
        div.className = 'll';
        div.textContent = t('logs.dmesg_error');
        box.appendChild(div);
      }
      if (manual) Common.toast(apiErrText(err), 'err');
    });
  }

  /* ---------- help ---------- */
  function openLogsHelp() {
    var body = '<p class="lead">' + esc(t('logs.help_p1')) + '</p>' +
      '<p class="lead">' + esc(t('logs.help_p2')) + '</p>' +
      '<p class="lead">' + esc(t('logs.help_p3')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('logs.help_kicker'), title: t('logs.help_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }

  /* ---------- events ---------- */
  Common.initShell({ page: 'logs', docTitleKey: 'logs.doc_title' });
  I18N.onChange(function () {
    updateAutoUi();
    updateTabUi();
    renderSources();
    renderFoot();
    if (dmesgLines.length) renderLines($('dmesgBox'), dmesgLines, { emptyKey: 'logs.dmesg_empty', tsClass: 't' });
  });

  $('logsRefreshBtn').addEventListener('click', function () {
    loadSources(true);
    loadLogs(true);
    loadDmesg(true);
  });
  $('logsDownloadAllBtn').addEventListener('click', function () {
    triggerDownload('/api/logs/download?source=all');
  });
  $('logFullDlBtn').addEventListener('click', function () {
    var view = resolveView();
    triggerDownload('/api/logs/download?source=' + encodeURIComponent(view.id));
  });
  $('logTabs').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('.log-tab') : null;
    if (!b) return;
    var tab = b.getAttribute('data-tab');
    if (!TABS[tab]) return;
    activeTab = tab;
    overrideSource = '';
    updateTabUi();
    loadLogs(false);
  });
  $('logPauseBtn').addEventListener('click', function () {
    autoOn = !autoOn;
    updateAutoUi();
  });
  $('logAutoToggle').addEventListener('change', function () {
    autoOn = !!this.checked;
    updateAutoUi();
    if (autoOn) loadLogs(false);
  });
  $('logCopyBtn').addEventListener('click', function () {
    var text = currentLines.join('\n');
    if (!text) { Common.toast(t('logs.empty'), 'err'); return; }
    Promise.resolve(Common.copyText(text)).then(function (ok) {
      Common.toast(ok ? t('logs.copied') : t('logs.copy_failed'), ok ? 'ok' : 'err');
    }, function () {
      Common.toast(t('logs.copy_failed'), 'err');
    });
  });
  $('srcList').addEventListener('click', function (e) {
    var btn = e.target.closest ? e.target.closest('button[data-act="download"]') : null;
    if (btn) {
      var id = btn.getAttribute('data-id');
      if (id) triggerDownload('/api/logs/download?source=' + encodeURIComponent(id));
      return;
    }
    var row = e.target.closest ? e.target.closest('.src-row') : null;
    if (!row) return;
    var sid = row.getAttribute('data-id');
    if (sid) selectSource(sid);
  });
  $('logsHelpBtn').addEventListener('click', openLogsHelp);
  $('dmesgHelpBtn').addEventListener('click', openLogsHelp);

  updateTabUi();
  updateAutoUi();
  renderFoot();
  loadSources(false);
  loadLogs(false);
  loadDmesg(false);
  timer = setInterval(function () {
    if (!autoOn) return;
    tick++;
    if (document.hidden && tick % 4 !== 0) return;
    loadLogs(false);
    if (tick % 4 === 0) loadDmesg(false);
    if (tick % 8 === 0) loadSources(false);
  }, REFRESH_MS);
})();
