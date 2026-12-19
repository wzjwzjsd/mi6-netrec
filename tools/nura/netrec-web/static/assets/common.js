/* Nura Recovery Web - shared shell, theme, polling, dialogs, helpers */
(function () {
  'use strict';

  var THEME_KEY = 'netrec.theme';
  var NAV = [
    { id: 'overview', href: '/', i18n: 'nav.overview', en: 'OVERVIEW', icon: 'overview' },
    { id: 'network', href: '/network', i18n: 'nav.network', en: 'TRANSFER', icon: 'network' },
    { id: 'flash', href: '/flash', i18n: 'nav.flash', en: 'FLASH', icon: 'flash' },
    { id: 'backup', href: '/backup', i18n: 'nav.backup', en: 'BACKUP', icon: 'backup' },
    { id: 'logs', href: '/logs', i18n: 'nav.logs', en: 'LOGS', icon: 'logs' },
    { id: 'settings', href: '/settings', i18n: 'nav.settings', en: 'SETTINGS', icon: 'settings' }
  ];
  var ICONS = {
    overview: '<rect x="7" y="7" width="14" height="14"/><rect x="27" y="7" width="14" height="14"/><rect x="7" y="27" width="14" height="14"/><rect x="27" y="27" width="14" height="14"/>',
    network: '<path d="M6 18c10-9 26-9 36 0M12 26c7-6 17-6 24 0M19 34c3-2 7-2 10 0"/><circle cx="24" cy="40" r="1.5" fill="currentColor"/>',
    flash: '<path d="M24 6v22M15 19l9 9 9-9M8 34v7h32v-7"/>',
    backup: '<path d="M8 10h32v10H8zM12 20v18h24V20M18 29h12"/>',
    logs: '<path d="M10 12h28M10 24h28M10 36h18"/>',
    settings: '<path d="M8 14h32M8 24h32M8 34h32"/><rect x="14" y="10" width="8" height="8"/><rect x="28" y="20" width="8" height="8"/><rect x="18" y="30" width="8" height="8"/>',
    sun: '<circle cx="24" cy="24" r="9"/><path d="M24 4v7M24 37v7M4 24h7M37 24h7M10 10l5 5M33 33l5 5M38 10l-5 5M15 33l-5 5"/>',
    logo: '<rect x="8" y="8" width="14" height="14"/><rect x="26" y="8" width="14" height="14"/><rect x="8" y="26" width="14" height="14"/><rect x="26" y="26" width="14" height="14" fill="currentColor"/>',
    logout: '<path d="M20 8H8v32h12M20 24h22M34 16l8 8-8 8"/>'
  };
  function icon(name, size, viewBox) {
    return '<svg width="' + (size || 20) + '" height="' + (size || 20) + '" viewBox="' + (viewBox || '0 0 48 48') +
      '" fill="none" stroke="currentColor" stroke-width="3" aria-hidden="true">' + (ICONS[name] || '') + '</svg>';
  }

  function t(key, vars, fallback) { return window.I18N.t(key, vars, fallback); }

  /* ---------- theme ---------- */
  function normTheme(x) { return x === 'light' ? 'light' : 'dark'; }
  function detectTheme() {
    try {
      var q = new URLSearchParams(location.search).get('theme');
      if (q === 'light' || q === 'dark') return q;
    } catch (e) {}
    try {
      var s = localStorage.getItem(THEME_KEY);
      if (s === 'light' || s === 'dark') return s;
    } catch (e) {}
    return 'dark';
  }
  function applyTheme(x) { document.documentElement.setAttribute('data-theme', normTheme(x)); }
  function updateThemeButtons() {
    var btn = document.getElementById('themeBtn');
    if (btn) {
      btn.setAttribute('title', t('theme.toggle'));
      btn.setAttribute('aria-label', t('theme.toggle'));
    }
  }
  function setTheme(x, save) {
    x = normTheme(x);
    applyTheme(x);
    if (save !== false) { try { localStorage.setItem(THEME_KEY, x); } catch (e) {} }
    updateThemeButtons();
    try { window.dispatchEvent(new CustomEvent('netrec:theme', { detail: x })); } catch (e) {}
  }
  function toggleTheme() { setTheme(document.documentElement.getAttribute('data-theme') === 'light' ? 'dark' : 'light'); }
  applyTheme(detectTheme());

  /* ---------- tiny helpers ---------- */
  function esc(s) {
    return String(s === undefined || s === null ? '' : s).replace(/[&<>"']/g, function (c) {
      return c === '&' ? '&amp;' : c === '<' ? '&lt;' : c === '>' ? '&gt;' : c === '"' ? '&quot;' : '&#39;';
    });
  }
  function fmtBytes(n) {
    n = Number(n);
    if (!isFinite(n) || n < 0) return t('common.dash');
    if (n < 1024) return Math.round(n) + ' B';
    var u = ['KB', 'MB', 'GB', 'TB'], i = -1;
    do { n /= 1024; i++; } while (n >= 1024 && i < u.length - 1);
    var s = n >= 100 ? n.toFixed(0) : n.toFixed(1).replace(/\.0$/, '');
    return s + ' ' + u[i];
  }
  function fmtLevel(pct) {
    pct = Number(pct);
    if (!isFinite(pct) || pct < 0) return null;
    if (pct >= 70) return t('signal.strong');
    if (pct >= 40) return t('signal.fair');
    return t('signal.weak');
  }
  function fmtSignal(pct) {
    var lv = fmtLevel(pct);
    if (lv === null) return t('common.dash');
    return t('signal.value', { p: Math.round(Number(pct)), level: lv });
  }
  function fmtTime(ms) {
    if (!ms) return '';
    var d = new Date(ms);
    if (isNaN(d.getTime())) return '';
    var lang = window.I18N ? I18N.getLang() : 'zh';
    try {
      return d.toLocaleTimeString(lang === 'zh' ? 'zh-CN' : 'en-US', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
    } catch (e) {
      function p(n) { return (n < 10 ? '0' : '') + n; }
      return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
    }
  }
  function infoRows(rows) {
    return '<dl class="dinfo">' + rows.map(function (r) {
      return '<div class="drow"><dt>' + esc(r[0]) + '</dt><dd' + (r[2] ? ' class="' + esc(r[2]) + '"' : '') + '>' + r[1] + '</dd></div>';
    }).join('') + '</dl>';
  }
  function toast(msg, type, ms) {
    var root = document.getElementById('toast-root');
    if (!root) { root = document.createElement('div'); root.id = 'toast-root'; root.className = 'toast-root'; document.body.appendChild(root); }
    var el = document.createElement('div');
    el.className = 'toast' + (type ? ' ' + type : '');
    el.textContent = msg;
    root.appendChild(el);
    setTimeout(function () { if (el.parentNode) el.parentNode.removeChild(el); }, ms || 2600);
  }
  function copyText(text) {
    function fallback() {
      try {
        var ta = document.createElement('textarea');
        ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
        document.body.appendChild(ta); ta.select();
        var ok = document.execCommand('copy');
        document.body.removeChild(ta);
        return ok;
      } catch (e) { return false; }
    }
    if (navigator.clipboard && navigator.clipboard.writeText) {
      return navigator.clipboard.writeText(text).then(function () { return true; }, fallback);
    }
    return Promise.resolve(fallback());
  }

  /* ---------- modal / confirm ---------- */
  var activeModal = null;
  function ensureRoots() {
    if (!document.getElementById('modal-root')) {
      var d = document.createElement('div'); d.id = 'modal-root'; document.body.appendChild(d);
    }
    if (!document.getElementById('toast-root')) {
      var tr = document.createElement('div'); tr.id = 'toast-root'; tr.className = 'toast-root'; document.body.appendChild(tr);
    }
  }
  function closeModal() {
    if (!activeModal) return;
    var m = activeModal; activeModal = null;
    if (m.mask && m.mask.parentNode) m.mask.parentNode.removeChild(m.mask);
    if (m.keyHandler) document.removeEventListener('keydown', m.keyHandler);
  }
  function openModal(opts) {
    opts = opts || {};
    closeModal(); ensureRoots();
    var root = document.getElementById('modal-root');
    var mask = document.createElement('div'); mask.className = 'mask show';
    var dlg = document.createElement('div');
    dlg.className = 'dialog tone-' + (opts.tone || 'accent');
    if (opts.width) dlg.style.width = opts.width;
    dlg.setAttribute('role', 'dialog'); dlg.setAttribute('aria-modal', 'true');
    var acts = opts.actions || [];
    var html = '';
    if (opts.kicker) html += '<div class="kick">' + esc(opts.kicker) + '</div>';
    if (opts.title) html += '<h2>' + esc(opts.title) + '</h2>';
    if (opts.body) html += opts.body;
    if (acts.length) {
      html += '<div class="actions' + (acts.length === 1 ? ' one' : '') + '">';
      acts.forEach(function (a, i) {
        var cls = 'btn' + (a.style === 'accent' ? ' btn-accent' : a.style === 'danger' ? ' btn-danger' : a.style === 'warn' ? ' btn-warn' : '');
        html += '<button type="button" class="' + cls + '" data-idx="' + i + '"' + (a.id ? ' id="' + esc(a.id) + '"' : '') +
          (a.disabled ? ' disabled' : '') + (a.title ? ' title="' + esc(a.title) + '"' : '') + '>' + esc(a.label) + '</button>';
      });
      html += '</div>';
    }
    dlg.innerHTML = html;
    mask.appendChild(dlg);
    root.appendChild(mask);
    var buttons = Array.prototype.slice.call(dlg.querySelectorAll('.actions .btn'));
    var labels = buttons.map(function (b) { return b.textContent; });
    var ctrl = {
      mask: mask, dialog: dlg, close: closeModal,
      el: function (sel) { return dlg.querySelector(sel); },
      setBusy: function (on, text, activeBtn) {
        buttons.forEach(function (b, i) {
          if (on) {
            b.disabled = true;
            if (text && (activeBtn ? b === activeBtn : i === buttons.length - 1)) {
              b.innerHTML = '<span class="spin"></span>' + esc(text);
            }
          } else {
            var a = acts[i] || {};
            b.disabled = !!a.disabled;
            b.textContent = labels[i];
          }
        });
      },
      setError: function (msg) {
        var e = dlg.querySelector('.modal-error');
        if (!msg) { if (e) e.style.display = 'none'; return; }
        if (!e) {
          e = document.createElement('div'); e.className = 'modal-error';
          var anchor = dlg.querySelector('.actions');
          if (anchor) dlg.insertBefore(e, anchor); else dlg.appendChild(e);
        }
        e.textContent = msg; e.style.display = 'block';
      }
    };
    buttons.forEach(function (b) {
      b.addEventListener('click', function () {
        if (b.disabled) return;
        var a = acts[Number(b.getAttribute('data-idx'))] || {};
        if (!opts.onAction) return;
        ctrl.setError('');
        var ret;
        try { ret = opts.onAction(a.value, ctrl, b); }
        catch (e) { ctrl.setError(e && e.message ? e.message : String(e)); return; }
        if (ret && typeof ret.then === 'function') {
          ctrl.setBusy(true, a.busyText || t('common.busy'), b);
          ret.then(function () {
            if (activeModal && activeModal.dialog === dlg) ctrl.setBusy(false);
          }, function (err) {
            if (activeModal && activeModal.dialog === dlg) {
              ctrl.setBusy(false);
              ctrl.setError(window.API ? API.errorText(err, { status: typeof err.status === 'number' }) : (err && err.message) || String(err));
            }
          });
        }
      });
    });
    var keyHandler = function (e) {
      if (e.key === 'Escape' && !opts.noEsc) closeModal();
    };
    document.addEventListener('keydown', keyHandler);
    activeModal = { mask: mask, dialog: dlg, keyHandler: keyHandler };
    if (opts.dismissible !== false) {
      mask.addEventListener('click', function (e) { if (e.target === mask) closeModal(); });
    }
    var autofocus = dlg.querySelector('[autofocus]');
    if (autofocus && autofocus.focus) { try { autofocus.focus(); } catch (e) {} }
    return ctrl;
  }
  function confirmDialog(o) {
    o = o || {};
    var acts = [{ label: o.cancelText || t('common.cancel'), value: 'cancel', style: 'plain' }];
    if (o.showConfirm !== false) {
      acts.push({
        label: o.confirmText || t('common.confirm'), value: 'confirm',
        style: o.confirmStyle || 'accent', disabled: !!o.confirmDisabled,
        title: o.confirmDisabledText || '',
        busyText: o.busyText || t('common.busy')
      });
    }
    return openModal({
      tone: o.tone || 'accent', kicker: o.kicker || '', title: o.title || '',
      body: o.body || '', actions: acts,
      dismissible: o.dismissible !== false, noEsc: o.noEsc,
      onAction: function (value, ctrl) {
        if (value === 'cancel') { ctrl.close(); return; }
        if (o.onConfirm) return o.onConfirm(ctrl);
      }
    });
  }
  function openLockHelp() {
    var body = '<p class="lead">' + esc(t('lock.explain_p1')) + '</p><p class="lead">' + esc(t('lock.explain_p2')) + '</p>';
    openModal({
      tone: 'accent', kicker: t('lock.card_title'), title: t('lock.explain_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }

  /* ---------- shell / polling ---------- */
  var shell = { page: 'overview', handlers: [], errHandlers: [], state: null, fetching: false, lastFetch: 0, paused: false, timer: null };
  function pageInfo() {
    for (var i = 0; i < NAV.length; i++) if (NAV[i].id === shell.page) return NAV[i];
    return NAV[0];
  }
  function isPlannedHref(href) {
    for (var i = 0; i < NAV.length; i++) if (NAV[i].href === href) return !!NAV[i].planned;
    return false;
  }
  function go(href) {
    if (isPlannedHref(href)) { toast(t('common.planned_toast')); return; }
    location.href = href;
  }
  function isConnected(st) {
    var net = (st && st.network) || {};
    if (net.wifi === 'up') return true;
    if (net.wifi === 'down' || net.wifi === 'connecting') return false;
    return !!net.ip;
  }
  function lockInfo(st) {
    var lock = (st && st.lock) || {};
    var state = lock.state || 'idle';
    var busy = state !== 'idle';
    var owner = lock.owner || '';
    return {
      busy: busy, idle: !busy, state: state, owner: owner,
      op: lock.op || state, percent: Number(lock.percent || 0),
      isWeb: owner === 'web', isDevice: busy && owner !== 'web'
    };
  }
  function lockReason(st) {
    var li = lockInfo(st);
    if (!li.busy) return '';
    return li.isWeb ? t('lock.reason_web') : t('lock.reason_device');
  }
  function lockStatusText(st) {
    var li = lockInfo(st);
    if (!li.busy) return t('status.idle');
    return li.isWeb ? t('status.web_busy') : t('status.device_busy');
  }
  function lockDetail(st) {
    var li = lockInfo(st);
    if (!li.busy) return '';
    var op = t('lock.op.' + li.state, null, li.op);
    var target = '';
    if (li.state === 'flash' && st.flash && st.flash.target) target = ' ' + st.flash.target;
    else if ((li.state === 'backup' || li.state === 'backup-stream') && st.backup && st.backup.partition) target = ' ' + st.backup.partition;
    else if (li.state === 'restore' && st.restore && st.restore.partition) target = ' ' + st.restore.partition;
    var pct = li.percent ? t('lock.percent', { p: Math.round(li.percent) }) : '';
    return t(li.isWeb ? 'lock.detail_web' : 'lock.detail_device', { op: op, target: target, pct: pct });
  }
  function applyLock(btn, st, extraDisabled) {
    if (!btn) return false;
    var li = lockInfo(st);
    var dis = li.busy || !!extraDisabled;
    btn.disabled = dis;
    if (li.busy) btn.setAttribute('title', lockReason(st));
    else if (!extraDisabled) btn.removeAttribute('title');
    return dis;
  }
  function sidebarHTML() {
    var info = pageInfo();
    var items = NAV.map(function (n) {
      var active = n.id === shell.page || (shell.page === 'overview' && n.id === 'overview');
      return '<a href="' + n.href + '" class="' + (active ? 'active' : '') + '" data-nav="' + n.id + '">' +
        icon(n.icon, 20) + '<span>' + esc(t(n.i18n)) + '</span>' +
        (n.planned ? '<span class="soon">' + esc(t('nav.soon')) + '</span>' : '<span class="en">' + esc(n.en) + '</span>') +
        '</a>';
    }).join('');
    return '<a class="brand" href="/"><span class="brand-mark">' + icon('logo', 26) + '</span>' +
      '<div>Nura<span class="dot">·</span>Recovery<small>' + esc(t('app.console')) + '</small></div></a>' +
      '<nav class="nav" aria-label="Main">' + items + '</nav>' +
      '<div class="side-foot"><b id="sideDevice">' + esc(t('dash.device_default')) + '</b>' +
      '<span id="sideVersion">Nura Recovery v3.0</span>' +
      '<div class="row"><span class="led off" id="sideLed"></span><span id="sideSession">' + esc(t('shell.session')) + '</span></div>' +
      '<div class="row" style="margin-top:8px"><a href="#" id="sideLogout">' + esc(t('shell.logout_link')) + '</a></div></div>';
  }
  function topbarHTML() {
    var info = pageInfo();
    return '<div class="crumb"><span>' + esc(t(info.i18n)) + '</span> <small>' + esc(t(info.i18n + '_en')) + '</small></div>' +
      '<div class="pill net-pill" id="netPill"><span class="sq muted"></span><span class="nowrap">' + esc(t('common.loading')) + '</span></div>' +
      '<div class="pill" id="lockPill"><span class="sq muted"></span><span>' + esc(t('status.label')) + '</span></div>' +
      '<button type="button" class="pill lang-pill" id="langBtn" title="' + esc(t('lang.toggle')) + '" aria-label="' + esc(t('lang.toggle')) + '">' +
      '中文 / EN' + '</button>' +
      '<button type="button" class="iconbtn" id="themeBtn" title="' + esc(t('theme.toggle')) + '" aria-label="' + esc(t('theme.toggle')) + '">' + icon('sun', 18) + '</button>' +
      '<button type="button" class="pill compact" id="topLogout">' + esc(t('logout_short')) + '</button>';
  }
  function bindChrome() {
    var sb = document.getElementById('sidebar');
    if (sb) {
      Array.prototype.forEach.call(sb.querySelectorAll('[data-nav]'), function (a) {
        a.addEventListener('click', function (e) {
          var n = a.getAttribute('data-nav');
          for (var i = 0; i < NAV.length; i++) {
            if (NAV[i].id === n && NAV[i].planned) { e.preventDefault(); toast(t('common.planned_toast')); return; }
          }
        });
      });
      var lo = document.getElementById('sideLogout');
      if (lo) lo.addEventListener('click', function (e) { e.preventDefault(); doLogout(); });
    }
    var lang = document.getElementById('langBtn');
    if (lang) lang.addEventListener('click', function () { I18N.toggleLang(); });
    var th = document.getElementById('themeBtn');
    if (th) th.addEventListener('click', function () { toggleTheme(); });
    var tlo = document.getElementById('topLogout');
    if (tlo) tlo.addEventListener('click', function () { doLogout(); });
  }
  function renderChrome() {
    var sb = document.getElementById('sidebar');
    var tb = document.getElementById('topbar');
    if (sb) sb.innerHTML = sidebarHTML();
    if (tb) tb.innerHTML = topbarHTML();
    bindChrome();
    updateThemeButtons();
    updateShell(shell.state);
  }
  function updateShell(st) {
    if (!st) return;
    var net = st.network || {};
    var connected = isConnected(st);
    var netPill = document.getElementById('netPill');
    if (netPill) {
      var txt = connected
        ? t('status.connected') + (net.ssid ? ' ' + net.ssid : '') + (net.ip ? ' · ' + net.ip : '')
        : t('status.disconnected') + (net.ssid ? ' ' + net.ssid : '');
      netPill.className = 'pill net-pill';
      netPill.innerHTML = '<span class="sq ' + (connected ? 'ok' : 'muted') + '"></span><span class="nowrap" title="' + esc(txt) + '">' + esc(txt) + '</span>';
    }
    var li = lockInfo(st);
    var lockPill = document.getElementById('lockPill');
    if (lockPill) {
      var cls = 'pill', sq = 'ok';
      if (li.busy) {
        if (li.isWeb) { cls = 'pill accent'; sq = 'ok'; }
        else { cls = 'pill warn'; sq = 'warn'; }
      }
      lockPill.className = cls;
      lockPill.innerHTML = '<span class="sq ' + sq + '"></span><span>' + esc(t('status.label') + lockStatusText(st)) + '</span>';
      lockPill.setAttribute('title', li.busy ? lockDetail(st) : t('status.idle'));
    }
    var sd = document.getElementById('sideDevice');
    if (sd) sd.textContent = st.device || t('dash.device_default');
    var sv = document.getElementById('sideVersion');
    if (sv) sv.textContent = t('set.recovery_name', { version: st.version || '3.0' }) + (st.build ? ' · ' + st.build : '');
    var ss = document.getElementById('sideSession');
    if (ss) ss.textContent = t('shell.session');
    var led = document.getElementById('sideLed');
    if (led) led.className = 'led' + (connected ? '' : ' off');
  }
  function handleOffline() {
    var netPill = document.getElementById('netPill');
    if (netPill) {
      netPill.className = 'pill net-pill';
      netPill.innerHTML = '<span class="sq muted"></span><span class="nowrap">' + esc(t('status.offline')) + '</span>';
    }
  }
  function fetchStatus() {
    if (shell.fetching) return Promise.resolve(shell.state);
    if (shell.paused) return Promise.resolve(shell.state);
    shell.fetching = true;
    shell.lastFetch = Date.now();
    return API.get('/api/status').then(function (d) {
      shell.fetching = false;
      shell.state = d;
      updateShell(d);
      shell.handlers.forEach(function (fn) { try { fn(d); } catch (e) { console.error(e); } });
      return d;
    }, function (err) {
      shell.fetching = false;
      shell.lastFetch = Date.now();
      if (err && err.status === 401) return null;
      handleOffline();
      shell.errHandlers.forEach(function (fn) { try { fn(err); } catch (e) {} });
      return null;
    });
  }
  function startPolling() {
    if (shell.timer) clearInterval(shell.timer);
    shell.timer = setInterval(function () {
      if (shell.paused) return;
      if (document.hidden && Date.now() - shell.lastFetch < 3000) return;
      fetchStatus();
    }, 1000);
  }
  function initShell(opts) {
    opts = opts || {};
    shell.page = opts.page || 'overview';
    if (opts.onStatus) shell.handlers.push(opts.onStatus);
    if (opts.onError) shell.errHandlers.push(opts.onError);
    if (opts.docTitleKey) document.title = t(opts.docTitleKey);
    renderChrome();
    I18N.onChange(function () {
      if (opts.docTitleKey) document.title = t(opts.docTitleKey);
      renderChrome();
    });
    startPolling();
    fetchStatus();
  }
  function pausePolling() { shell.paused = true; }
  function resumePolling() { shell.paused = false; shell.lastFetch = 0; fetchStatus(); }
  function doLogout() {
    API.del('/api/session', { redirectOn401: false }).then(function () {
      location.replace('/login');
    }, function () {
      location.replace('/login');
    });
  }

  /* ---------- wait overlay / reboot ---------- */
  var waitProbeTimer = null;
  var waitProbeBusy = false;
  function showWaitOverlay(opts) {
    opts = opts || {};
    pausePolling();
    if (waitProbeTimer) { clearInterval(waitProbeTimer); waitProbeTimer = null; }
    var paras = opts.paragraphs || [];
    var body = '<div class="row" style="gap:12px;align-items:flex-start"><span class="spin"></span><div class="grow">' +
      paras.map(function (p, i) {
        return '<p class="lead" style="' + (i < paras.length - 1 ? 'margin-bottom:6px' : '') + '">' + esc(p) + '</p>';
      }).join('') + '</div></div>';
    if (opts.note) body += '<div class="conseq warn">' + esc(opts.note) + '</div>';
    openModal({
      tone: 'warn', kicker: opts.kicker || '', title: opts.title || '', body: body,
      actions: [{ label: opts.buttonLabel || t('reboot.relogin'), value: 'go', style: 'accent' }],
      dismissible: false, noEsc: true,
      onAction: function (v, ctrl) { ctrl.close(); location.href = '/login'; }
    });
    if (opts.pollSession !== false) {
      waitProbeTimer = setInterval(function () {
        if (waitProbeBusy) return;
        waitProbeBusy = true;
        fetch('/api/session', { credentials: 'same-origin', cache: 'no-store' })
          .then(function (r) { return r.json(); })
          .then(function (d) {
            waitProbeBusy = false;
            if (d && d.ok && d.authenticated === false) {
              clearInterval(waitProbeTimer); waitProbeTimer = null;
              location.replace('/login');
            }
          }, function () { waitProbeBusy = false; });
      }, 2500);
    }
  }
  function showRebootWait() {
    showWaitOverlay({
      title: t('reboot.wait_title'),
      paragraphs: [t('reboot.wait_text'), t('reboot.wait_hint')],
      buttonLabel: t('reboot.relogin')
    });
  }
  function openRebootConfirm() {
    var st = shell.state || {};
    var li = lockInfo(st);
    var rows = infoRows([
      [t('reboot.object'), esc(t('reboot.object_val'))],
      [t('reboot.state'), esc(li.busy ? t('reboot.state_busy') : t('reboot.state_idle'))],
      [t('reboot.size'), esc(t('common.na'))],
      ['md5', esc(t('common.na'))]
    ]);
    var body = '<p class="lead">' + esc(t('reboot.sub')) + '</p>' + rows +
      '<div class="conseq danger"><b>' + esc(t('reboot.consequence')) + '</b>' + esc(t('reboot.consequence_text')) + '</div>';
    return confirmDialog({
      kicker: t('reboot.kicker'), title: t('reboot.title'), tone: 'danger', body: body,
      confirmText: t('reboot.confirm'), confirmStyle: 'danger', busyText: t('reboot.working'),
      confirmDisabled: li.busy, confirmDisabledText: li.busy ? lockReason(st) : '',
      dismissible: false,
      onConfirm: function (ctrl) {
        return API.post('/api/reboot', { confirm: true, target: 'system' }).then(function () {
          ctrl.close();
          showRebootWait();
        }, function (err) {
          if (err && err.status === 0) {
            ctrl.close();
            showRebootWait();
            return;
          }
          throw err;
        });
      }
    });
  }

  /* ---------- danger confirm: checkbox + hold ---------- */
  function dangerConfirm(o) {
    o = o || {};
    var holdMs = o.holdMs || 2000;
    var body = (o.body || '') +
      '<label class="risk-check"><input type="checkbox" id="riskAck"><span>' + esc(o.ackText || '') + '</span></label>' +
      '<div class="hold-wrap"><button type="button" class="btn btn-danger btn-lg hold-btn" id="holdBtn" disabled>' +
      '<span class="hold-fill" id="holdFill"></span><span class="hold-label" id="holdLabel">' + esc(o.holdText || '') + '</span></button></div>';
    var busy = false, holding = false, started = 0, raf = null;
    var ctrl = openModal({
      tone: o.tone || 'danger', kicker: o.kicker || '', title: o.title || '', body: body,
      actions: [{ label: t('common.cancel'), value: 'cancel', style: 'plain' }],
      dismissible: o.dismissible === false, noEsc: false,
      onAction: function (v, c) { if (v === 'cancel') { stopHold(); c.close(); } }
    });
    var ack = ctrl.el('#riskAck');
    var hb = ctrl.el('#holdBtn');
    var fill = ctrl.el('#holdFill');
    var lab = ctrl.el('#holdLabel');
    function stopHold() {
      holding = false;
      if (raf) { cancelAnimationFrame(raf); raf = null; }
      if (fill) fill.style.width = '0';
    }
    function resetBtn() { if (hb) hb.disabled = busy || !(ack && ack.checked); }
    function tick() {
      if (!holding) return;
      var p = Math.min(1, (Date.now() - started) / holdMs);
      if (fill) fill.style.width = (p * 100) + '%';
      if (p >= 1) { stopHold(); fire(); return; }
      raf = requestAnimationFrame(tick);
    }
    function startHold(e) {
      if (busy || !hb || hb.disabled || holding) return;
      if (e && e.preventDefault) e.preventDefault();
      holding = true; started = Date.now();
      if (fill) fill.style.width = '0';
      if (e && e.pointerId !== undefined && hb.setPointerCapture) {
        try { hb.setPointerCapture(e.pointerId); } catch (err) {}
      }
      raf = requestAnimationFrame(tick);
    }
    function fire() {
      if (busy) return;
      busy = true; if (hb) hb.disabled = true;
      if (lab) lab.textContent = o.busyText || t('common.busy');
      if (ctrl.setError) ctrl.setError('');
      var ret;
      try { ret = o.onConfirm ? o.onConfirm(ctrl) : null; }
      catch (err) { busy = false; resetBtn(); if (lab) lab.textContent = o.holdText || ''; ctrl.setError(err.message || String(err)); return; }
      function done() {
        if (activeModal && activeModal.dialog === ctrl.dialog) {
          busy = false; resetBtn();
          var a2 = ctrl.el('#holdBtn'); if (a2) a2.disabled = !(ack && ack.checked);
        }
      }
      if (ret && typeof ret.then === 'function') {
        ret.then(done, function (err) {
          if (activeModal && activeModal.dialog === ctrl.dialog) {
            busy = false; resetBtn();
            if (lab) lab.textContent = o.holdText || '';
            if (ctrl.setError) ctrl.setError(window.API ? API.errorText(err, { status: true }) : (err && err.message) || String(err));
          }
        });
      } else { done(); if (lab) lab.textContent = o.holdText || ''; }
    }
    if (ack) ack.addEventListener('change', resetBtn);
    if (hb) {
      hb.addEventListener('pointerdown', startHold);
      hb.addEventListener('pointerup', stopHold);
      hb.addEventListener('pointercancel', stopHold);
      hb.addEventListener('pointerleave', stopHold);
      hb.addEventListener('keydown', function (e) {
        if ((e.key === ' ' || e.key === 'Enter') && !e.repeat) startHold(e);
      });
      hb.addEventListener('keyup', function (e) {
        if (e.key === ' ' || e.key === 'Enter') stopHold();
      });
      hb.addEventListener('blur', stopHold);
    }
    return ctrl;
  }

  window.Common = {
    icon: icon, esc: esc, fmtBytes: fmtBytes, fmtSignal: fmtSignal, fmtLevel: fmtLevel,
    fmtTime: fmtTime, infoRows: infoRows, toast: toast, copyText: copyText,
    openModal: openModal, closeModal: closeModal, confirmDialog: confirmDialog,
    openLockHelp: openLockHelp, dangerConfirm: dangerConfirm,
    initShell: initShell, refreshStatus: fetchStatus,
    getState: function () { return shell.state; },
    pausePolling: pausePolling, resumePolling: resumePolling,
    lockInfo: lockInfo, lockReason: lockReason, lockDetail: lockDetail,
    lockStatusText: lockStatusText, applyLock: applyLock, isConnected: isConnected,
    go: go, isPlannedHref: isPlannedHref,
    showWaitOverlay: showWaitOverlay, showRebootWait: showRebootWait,
    openRebootConfirm: openRebootConfirm, logout: doLogout,
    setTheme: setTheme, toggleTheme: toggleTheme, applyTheme: applyTheme, detectTheme: detectTheme,
    onLangChange: function (fn) { I18N.onChange(fn); }
  };
})();
