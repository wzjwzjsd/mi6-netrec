/* Nura Recovery Web - settings page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var state = null;
  var versionInfo = null;
  var sshCmd = '';

  function $(id) { return document.getElementById(id); }

  function syncThemeSeg() {
    var cur = document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
    Array.prototype.forEach.call(document.querySelectorAll('#themeSeg button'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-t') === cur);
    });
  }
  function syncLangSeg() {
    var cur = I18N.getLang();
    Array.prototype.forEach.call(document.querySelectorAll('#langSeg button'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-l') === cur);
    });
  }

  function renderAbout() {
    var st = state || {};
    var ver = versionInfo || {};
    var device = st.device || ver.device || t('dash.device_default');
    var version = st.version || ver.version || '3.0';
    var build = st.build || ver.build || t('common.unknown');
    var kernel = st.kernel || ver.kernel || t('common.unknown');
    $('aboutDevice').textContent = device;
    $('aboutVersion').textContent = t('set.recovery_name', { version: version });
    $('aboutBuild').textContent = build;
    $('aboutKernel').textContent = kernel;
  }
  function renderSsh() {
    var net = (state && state.network) || {};
    var svcs = (state && state.services) || {};
    var ip = Common.isConnected(state || {}) ? (net.ip || '') : '';
    var ports = (svcs.ssh_ports && svcs.ssh_ports.length) ? svcs.ssh_ports.join(' / ') : '22 / 2222';
    sshCmd = ip ? 'ssh root@' + ip : '';
    $('sshText').textContent = ip ? (sshCmd + ' · ' + t('net.ssh_port') + ' ' + ports) : t('set.no_ip');
    $('copySshBtn').disabled = !ip;
  }
  function renderLock() {
    var st = state || {};
    var li = Common.lockInfo(st);
    Common.applyLock($('rebootBtn'), st);
    if (!li.busy) $('rebootBtn').removeAttribute('title');
  }
  function renderAll() {
    renderAbout();
    renderSsh();
    renderLock();
  }

  function onStatus(st) {
    state = st;
    renderAll();
  }

  Common.initShell({ page: 'settings', docTitleKey: 'set.doc_title', onStatus: onStatus });
  API.get('/api/version').then(function (d) {
    versionInfo = d || null;
    renderAbout();
  }, function () {});

  I18N.onChange(function () {
    syncLangSeg();
    syncThemeSeg();
    renderAll();
  });
  window.addEventListener('netrec:theme', syncThemeSeg);

  Array.prototype.forEach.call(document.querySelectorAll('#themeSeg button'), function (b) {
    b.addEventListener('click', function () {
      Common.setTheme(b.getAttribute('data-t'));
      syncThemeSeg();
    });
  });
  Array.prototype.forEach.call(document.querySelectorAll('#langSeg button'), function (b) {
    b.addEventListener('click', function () {
      I18N.setLang(b.getAttribute('data-l'));
      syncLangSeg();
    });
  });
  $('rebootBtn').addEventListener('click', function () {
    var st = state || {};
    if (Common.lockInfo(st).busy) { Common.toast(Common.lockReason(st)); return; }
    Common.openRebootConfirm();
  });
  $('logoutBtn').addEventListener('click', function () { Common.logout(); });
  $('logsBtn').addEventListener('click', function () { Common.go('/logs'); });
  $('copySshBtn').addEventListener('click', function () {
    if (!sshCmd) return;
    Common.copyText(sshCmd).then(function (ok) {
      if (ok) Common.toast(t('set.copied_ssh'), 'ok');
      else Common.toast(t('common.copied'));
    });
  });

  syncThemeSeg();
  syncLangSeg();
  renderAll();
})();
