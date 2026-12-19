/* Nura Recovery Web - network & transfer page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var state = null;
  var aps = [];
  var scanLoading = false;
  var scanError = '';
  var apsKey = '';

  function $(id) { return document.getElementById(id); }
  function isOpenSecurity(sec) {
    var u = String(sec || '').toUpperCase();
    return !u || u === 'OPEN' || u === 'NONE' || u === '--' || u === 'OPEN_NETWORK';
  }
  function secLabel(sec) {
    if (isOpenSecurity(sec)) return t('net.sec_open');
    var u = String(sec).toUpperCase();
    if (u.indexOf('WPA3') >= 0 && u.indexOf('WPA2') >= 0) return 'WPA2/WPA3';
    if (u.indexOf('WPA3') >= 0) return t('net.sec_wpa3');
    if (u.indexOf('WPA2') >= 0) return t('net.sec_wpa2');
    if (u.indexOf('WEP') >= 0) return t('net.sec_wep');
    return String(sec);
  }
  function bandLabel(freq) {
    freq = Number(freq);
    if (!isFinite(freq) || freq <= 0) return '';
    if (freq >= 2400 && freq < 3000) return '2.4 GHz';
    if (freq >= 4900 && freq < 6000) return '5 GHz';
    return (freq / 1000).toFixed(1) + ' GHz';
  }
  function metaText(ap) {
    var parts = [secLabel(ap.security), bandLabel(ap.freq)];
    if (ap.signal_dbm !== undefined && ap.signal_dbm !== null && ap.signal_dbm !== '') {
      parts.push(ap.signal_dbm + ' dBm');
    }
    return parts.filter(Boolean).join(' · ');
  }
  function barsHtml(pct) {
    var n = 0;
    pct = Number(pct);
    if (isFinite(pct)) {
      if (pct >= 75) n = 4; else if (pct >= 50) n = 3; else if (pct >= 25) n = 2; else if (pct > 0) n = 1;
    }
    var s = '';
    for (var i = 0; i < 4; i++) s += '<i class="' + (i < n ? 'on' : '') + '"></i>';
    return '<span class="sig" aria-hidden="true">' + s + '</span>';
  }

  function renderStatus(st) {
    var net = st.network || {};
    var svcs = st.services || {};
    var connected = Common.isConnected(st);
    var ip = net.ip || '';
    $('curSsid').textContent = connected ? (net.ssid || '—') : t('net.current_none');
    $('curSignal').textContent = connected ? Common.fmtSignal(net.signal) : t('common.dash');
    $('curIp').textContent = connected && ip ? ip : t('common.dash');
    $('curGw').textContent = connected ? (net.gateway || net.gw || t('common.dash')) : t('common.dash');
    $('curSsh').textContent = connected && ip ? 'ssh root@' + ip : t('common.dash');
    var web = $('curWeb');
    web.textContent = location.origin;
    web.href = location.origin;
    $('infoSsh').textContent = connected && ip ? 'ssh root@' + ip : t('common.dash');
    $('infoSsh').title = connected && ip ? 'ssh root@' + ip : '';
    var ports = (svcs.ssh_ports && svcs.ssh_ports.length) ? svcs.ssh_ports.join(' / ') : '22 / 2222';
    $('infoPorts').textContent = ports;
    $('infoWeb').textContent = location.origin;
    $('infoWeb').title = location.origin;
    var sshUp = !!svcs.ssh;
    var webUp = svcs.web !== false;
    var port = svcs.web_port || 8080;
    $('infoSvc').innerHTML =
      (sshUp ? '<span class="ok-text">' + Common.esc(t('dash.ssh_running')) + '</span>'
        : '<span class="danger-text">' + Common.esc(t('dash.ssh_stopped')) + '</span>') + ' · ' +
      (webUp ? '<span class="ok-text">' + Common.esc(t('dash.web_running')) + '</span>'
        : '<span class="danger-text">' + Common.esc(t('dash.web_stopped')) + '</span>') +
      ' · :' + Common.esc(port);
    var li = Common.lockInfo(st);
    var banner = $('netLockBanner');
    banner.classList.toggle('hidden', !li.busy);
    if (li.busy) {
      banner.textContent = t('net.lock_banner');
      banner.title = Common.lockDetail(st);
    } else {
      banner.removeAttribute('title');
    }
  }

  function renderScanMeta() {
    $('scanCount').textContent = scanLoading ? t('net.scanning') : t('net.scan_results', { n: aps.length });
    var sb = $('scanBtn');
    sb.disabled = scanLoading;
    sb.textContent = scanLoading ? t('net.scanning') : t('net.rescan');
    var eb = $('scanError');
    if (scanError && !scanLoading) {
      eb.textContent = scanError;
      eb.classList.remove('hidden');
    } else {
      eb.classList.add('hidden');
      eb.textContent = '';
    }
  }

  function renderAps() {
    var box = $('apList');
    var st = state || {};
    var net = st.network || {};
    var li = Common.lockInfo(st);
    var connected = Common.isConnected(st);
    var reason = Common.lockReason(st);
    if (scanLoading && !aps.length) {
      box.innerHTML = '<div class="empty"><span class="spin" style="display:inline-block;vertical-align:middle;width:16px;height:16px;border-width:2px;margin-right:8px"></span>' +
        Common.esc(t('net.scanning')) + '</div>';
      return;
    }
    if (!aps.length) {
      box.innerHTML = '<div class="empty">' + Common.esc(t('net.no_aps')) + '</div>';
      return;
    }
    box.innerHTML = aps.map(function (ap, idx) {
      var isConn = !!ap.connected || (connected && ap.ssid === net.ssid);
      var open = isOpenSecurity(ap.security);
      var pct = ap.signal_pct;
      var tag = isConn ? '<span class="ap-tag on">' + Common.esc(t('net.connected_tag')) + '</span>'
        : (open ? '<span class="ap-tag">' + Common.esc(t('net.open_tag')) + '</span>'
          : '<span class="ap-tag">' + Common.esc(t('net.need_password')) + '</span>');
      var disabled = li.busy ? ' disabled' : '';
      var title = li.busy ? ' title="' + Common.esc(reason) + '"' : '';
      var btn = isConn
        ? '<button type="button" class="btn btn-danger" data-act="disconnect"' + disabled + title + '>' + Common.esc(t('net.disconnect_reboot')) + '</button>'
        : '<button type="button" class="btn' + (open ? '' : ' btn-accent') + '" data-act="connect" data-idx="' + idx + '"' + disabled + title + '>' + Common.esc(t('net.connect')) + '</button>';
      return '<div class="ap' + (isConn ? ' cur-row' : '') + '">' +
        barsHtml(pct) +
        '<span class="ap-name" title="' + Common.esc(ap.ssid) + '">' + Common.esc(ap.ssid || t('common.unknown')) + '</span>' +
        '<span class="ap-meta">' + Common.esc(metaText(ap)) + '</span>' +
        tag + '<span class="spacer"></span>' + btn + '</div>';
    }).join('');
  }

  function maybeRenderAps() {
    var st = state || {};
    var net = st.network || {};
    var li = Common.lockInfo(st);
    var key = JSON.stringify([aps, li.busy, li.isWeb, net.ssid, Common.isConnected(st), scanLoading]);
    if (key === apsKey) return;
    apsKey = key;
    renderAps();
  }

  function doScan() {
    if (scanLoading) return;
    scanLoading = true;
    scanError = '';
    apsKey = '';
    renderScanMeta();
    renderAps();
    API.post('/api/wifi/scan', {}).then(function (d) {
      aps = (d && d.aps) || [];
    }, function (err) {
      scanError = API.errorText(err, { status: true }) || t('net.scan_failed');
    }).then(function () {
      scanLoading = false;
      apsKey = '';
      renderScanMeta();
      renderAps();
    });
  }

  function openPasswordModal(ap) {
    var body = '<p class="lead" style="margin-bottom:8px">' + Common.esc(metaText(ap) || secLabel(ap.security)) + '</p>' +
      '<div class="field"><label>' + Common.esc(t('net.wifi_pass_label')) + '</label>' +
      '<div class="row" style="gap:6px">' +
      '<input class="input" id="wifiPsk" type="password" autocomplete="new-password" autofocus placeholder="' + Common.esc(t('net.wifi_pass_ph')) + '">' +
      '<button type="button" class="btn" id="pskToggle">' + Common.esc(t('net.wifi_pass_show')) + '</button>' +
      '</div></div>';
    var ctrl = Common.confirmDialog({
      kicker: t('net.wifi_pass_kicker'), title: t('net.wifi_pass_title', { ssid: ap.ssid }),
      tone: 'accent', body: body, confirmText: t('net.wifi_pass_next'), confirmStyle: 'accent',
      onConfirm: function (c) {
        var inp = c.el('#wifiPsk');
        var psk = inp ? inp.value : '';
        if (!psk.length) { c.setError(t('net.wifi_pass_required')); return; }
        c.close();
        openWifiConfirm(ap, psk);
      }
    });
    if (!ctrl) return;
    var inp = ctrl.el('#wifiPsk');
    var tg = ctrl.el('#pskToggle');
    if (tg && inp) {
      tg.addEventListener('click', function () {
        var show = inp.type === 'password';
        inp.type = show ? 'text' : 'password';
        tg.textContent = show ? t('net.wifi_pass_hide') : t('net.wifi_pass_show');
        inp.focus();
      });
    }
    if (inp) {
      inp.addEventListener('keydown', function (e) {
        if (e.key === 'Enter') {
          e.preventDefault();
          var confirmBtn = ctrl.dialog.querySelector('.actions .btn-accent');
          if (confirmBtn) confirmBtn.click();
        }
      });
    }
  }

  function showNetRebootWait() {
    Common.showWaitOverlay({
      title: t('net.reboot_wait_title'),
      paragraphs: [t('net.reboot_wait_text'), t('net.reboot_wait_hint')],
      note: t('net.reboot_wait_rule'),
      buttonLabel: t('reboot.relogin')
    });
  }
  /* Network switch / disconnect reboots the device immediately, so the HTTP
   * request often never returns (the link drops mid-request).  Show the
   * "restarting / reconnect" overlay *before* sending the request; keep it up
   * while the device is away, and let the overlay's session probe redirect to
   * /login once the device is back with a new connection code.  Only a real
   * HTTP error (e.g. lock-busy / device rejected the request) closes it. */
  function sendRebootRequest(promise) {
    showNetRebootWait();
    promise.then(function () {
      /* expected: the device saves the profile and reboots; keep waiting */
    }, function (err) {
      if (err && err.status === 0) return; /* link drop during reboot */
      Common.closeModal();
      Common.toast(API.errorText(err, { status: true }), 'err');
      Common.refreshStatus();
    });
  }

  function openWifiConfirm(ap, psk) {
    var st = state || {};
    var net = st.network || {};
    var li = Common.lockInfo(st);
    var same = !!net.ssid && ap.ssid === net.ssid;
    var detail = ap.ssid + '（' + secLabel(ap.security) + (bandLabel(ap.freq) ? ' · ' + bandLabel(ap.freq) : '') + '）';
    var consequence = same ? t('net.wifi_same_consequence_text') : t('net.wifi_consequence_text');
    var body = Common.infoRows([
      [t('net.wifi_object'), Common.esc(detail)],
      [t('net.wifi_action'), Common.esc(same ? t('net.wifi_action_same') : t('net.wifi_action_val'))],
      [t('common.size'), Common.esc(t('common.na'))],
      [t('common.md5'), Common.esc(t('common.na'))]
    ]) + '<div class="conseq ' + (same ? 'info' : 'warn') + '"><b>' + Common.esc(t('net.wifi_consequence')) + '</b>' + Common.esc(consequence) + '</div>';
    Common.confirmDialog({
      kicker: t('net.wifi_kicker'),
      title: same ? t('net.wifi_title_same', { ssid: ap.ssid }) : t('net.wifi_title', { ssid: ap.ssid }),
      tone: same ? 'accent' : 'warn', body: body,
      confirmText: same ? t('net.connect') : t('net.wifi_confirm'),
      confirmStyle: same ? 'accent' : 'warn',
      busyText: same ? t('net.connecting') : t('net.wifi_saving'),
      dismissible: false,
      confirmDisabled: li.busy, confirmDisabledText: li.busy ? Common.lockReason(st) : '',
      onConfirm: function (ctrl) {
        var req = function () {
          return API.post('/api/wifi/connect', {
            ssid: ap.ssid, security: ap.security || 'OPEN', psk: psk || '', confirm: true
          });
        };
        if (same) {
          return req().then(function (res) {
            ctrl.close();
            Common.toast(t('net.wifi_done', { ssid: (res && res.ssid) || ap.ssid }), 'ok');
            Common.refreshStatus();
            doScan();
          });
        }
        /* different SSID: R30 saves profile + reboots; overlay first */
        sendRebootRequest(req());
      }
    });
  }

  function openDisconnectConfirm() {
    var st = state || {};
    var net = st.network || {};
    var li = Common.lockInfo(st);
    var ssid = net.ssid || '—';
    var obj = ssid + '（' + t('status.connected') + (net.ip ? ' · ' + net.ip : '') + '）';
    var body = Common.infoRows([
      [t('net.wifi_object'), Common.esc(obj)],
      [t('net.wifi_action'), Common.esc(t('net.wifi_dis_action'))],
      [t('common.size'), Common.esc(t('common.na'))],
      [t('common.md5'), Common.esc(t('common.na'))]
    ]) + '<div class="conseq danger"><b>' + Common.esc(t('net.wifi_dis_consequence')) + '</b>' + Common.esc(t('net.wifi_dis_consequence_text')) + '</div>';
    Common.confirmDialog({
      kicker: t('net.wifi_dis_kicker'), title: t('net.wifi_dis_title', { ssid: ssid }),
      tone: 'danger', body: body,
      confirmText: t('net.wifi_dis_confirm'), confirmStyle: 'danger',
      busyText: t('net.wifi_saving'), dismissible: false,
      confirmDisabled: li.busy, confirmDisabledText: li.busy ? Common.lockReason(st) : '',
      onConfirm: function (ctrl) {
        /* disconnect deletes the profile + reboots; overlay first */
        sendRebootRequest(API.post('/api/wifi/disconnect', { confirm: true }));
      }
    });
  }

  function openTransferModal() {
    var st = state || {};
    var net = st.network || {};
    var host = net.ip || location.hostname || '设备IP';
    var url = location.origin;
    var upCmd = 'scp netrec-nura.img \\\n  root@' + host + ':/cache/images/';
    var downCmd = 'scp root@' + host + ':/cache/backups/recovery-orig.img \\\n  .';
    var body = '<p class="dnote">' + Common.esc(t('net.transfer_web', { url: url })) + '</p>' +
      '<div><span class="dlabel">' + Common.esc(t('net.transfer_scp_up')) + '</span>' +
      '<div class="dcmd">' + Common.esc(upCmd) + '</div></div>' +
      '<div><span class="dlabel">' + Common.esc(t('net.transfer_scp_down')) + '</span>' +
      '<div class="dcmd">' + Common.esc(downCmd) + '</div></div>' +
      '<div class="chips"><span class="chip">' + Common.esc(t('net.transfer_chip1')) + '</span>' +
      '<span class="chip">' + Common.esc(t('net.transfer_chip2')) + '</span>' +
      '<span class="chip">' + Common.esc(t('net.transfer_chip3')) + '</span></div>' +
      '<p class="dnote">' + Common.esc(t('net.transfer_note')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('net.transfer_kicker'), title: t('net.transfer_title'), body: body,
      actions: [{ label: t('common.close'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }

  function onStatus(st) {
    state = st;
    renderStatus(st);
    maybeRenderAps();
  }

  Common.initShell({ page: 'network', docTitleKey: 'net.doc_title', onStatus: onStatus });
  I18N.onChange(function () {
    apsKey = '';
    if (state) renderStatus(state);
    renderScanMeta();
    renderAps();
  });

  $('refreshBtn').addEventListener('click', function () {
    Common.refreshStatus().then(function () { Common.toast(t('common.refreshed')); });
  });
  $('scanBtn').addEventListener('click', doScan);
  $('transferHelpBtn').addEventListener('click', openTransferModal);
  $('imageUpload').addEventListener('click', function () { Common.go('/flash'); });
  $('backupDownload').addEventListener('click', function () { Common.go('/backup'); });
  $('apList').addEventListener('click', function (e) {
    var btn = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (!btn || btn.disabled) return;
    var st = state || {};
    if (Common.lockInfo(st).busy) { Common.toast(Common.lockReason(st)); return; }
    var act = btn.getAttribute('data-act');
    if (act === 'disconnect') {
      openDisconnectConfirm();
    } else if (act === 'connect') {
      var idx = Number(btn.getAttribute('data-idx'));
      var ap = aps[idx];
      if (!ap) return;
      if (isOpenSecurity(ap.security)) openWifiConfirm(ap, '');
      else openPasswordModal(ap);
    }
  });

  renderScanMeta();
  doScan();
})();
