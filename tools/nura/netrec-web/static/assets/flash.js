/* Nura Recovery Web - images & flash page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var state = null;
  var images = null;
  var imagesLoading = false;
  var lastImagesCount = null;
  var selectedImage = '';
  var target = '';
  var mode = 'dryrun';
  var check = null;
  var checkLoading = false;
  var checkFailed = false;
  var checkError = '';
  var lockSig = '';
  var stage = 'main';
  var upload = { xhr: null, active: false, file: null, dest: 'cache', loaded: 0, total: 0, started: 0 };
  var flashState = null;
  var activeOp = false;
  var opStartedAt = 0;
  var pollTimer = null;
  var pollBusy = false;
  var recent = [];
  var recentKeys = {};
  var resultObj = null;
  var finishedAt = 0;

  function $(id) { return document.getElementById(id); }
  function esc(s) { return Common.esc(s); }
  function isTerminal(s) { return s === 'done' || s === 'error' || s === 'cancelled'; }
  function activeState(s) { return s === 'precheck' || s === 'running' || s === 'verifying'; }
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
  function fmtEta(d) {
    d = d || {};
    var total = Number(d.total || 0), written = Number(d.written || 0), speed = Number(d.speed || 0);
    if (!(speed > 0) || !(total > written)) return t('common.dash');
    var sec = Math.max(1, Math.ceil((total - written) / speed));
    return t('flash.eta_sec', { n: sec });
  }
  function lockBusy() { return Common.lockInfo(state || {}).busy; }
  function lockTitleReason() { return Common.lockReason(state || {}); }
  function findImage(name) {
    if (!images) return null;
    for (var i = 0; i < images.length; i++) if (images[i].name === name) return images[i];
    return null;
  }
  function triggerDownload(url) {
    var a = document.createElement('a');
    a.href = url;
    a.style.display = 'none';
    document.body.appendChild(a);
    try { a.click(); } catch (e) {}
    setTimeout(function () { if (a.parentNode) a.parentNode.removeChild(a); }, 500);
  }
  function apiErrText(err) { return API.errorText(err, { status: true }); }

  /* ---------- image list ---------- */
  function renderSpace() {
    var stor = (state && state.storage) || {};
    var cache = Number(stor.cache_free || 0);
    var ram = Number(stor.ram_free || 0);
    $('spaceInfo').textContent = t('flash.space_info', {
      cache: stor.cache_free === undefined ? t('common.dash') : Common.fmtBytes(cache),
      ram: stor.ram_free === undefined ? t('common.dash') : Common.fmtBytes(ram)
    });
    $('ramNote').classList.toggle('hidden', upload.dest !== 'ram');
    renderTargetCaps();
  }
  function renderTargetCaps() {
    var parts = (state && state.partitions) || {};
    Array.prototype.forEach.call(document.querySelectorAll('#targets .target'), function (el) {
      var p = el.getAttribute('data-t');
      var cap = el.querySelector('.cap');
      if (!cap) return;
      var psz = parts[p] && Number(parts[p].size || 0);
      cap.textContent = psz > 0 ? Common.fmtBytes(psz) : '';
    });
  }

  function renderImages() {
    var box = $('imgList');
    var li = Common.lockInfo(state || {});
    var reason = lockTitleReason();
    var arr = images || [];
    var p = 0, r = 0;
    arr.forEach(function (im) { if (im.source === 'ram') r++; else p++; });
    $('imgCount').textContent = t('flash.images_count', { n: arr.length, p: p, r: r });
    if (selectedImage && !findImage(selectedImage)) {
      selectedImage = '';
      check = null; checkFailed = false; checkError = '';
    }
    if (!arr.length) {
      box.innerHTML = '<div class="empty">' + esc(images === null && imagesLoading ? t('common.loading') : t('flash.no_images')) + '</div>';
      return;
    }
    box.innerHTML = arr.map(function (im) {
      var isRam = im.source === 'ram';
      var sel = im.name === selectedImage;
      var disDel = li.busy ? ' disabled' : '';
      var title = li.busy ? ' title="' + esc(reason) + '"' : '';
      var path = im.path || (isRam ? '/images' : '/cache/images');
      return '<div class="img-row' + (sel ? ' sel' : '') + '" data-name="' + esc(im.name) + '">' +
        '<span class="radio" aria-hidden="true"></span>' +
        '<div class="img-info">' +
          '<div class="nm" title="' + esc(im.name) + '">' + esc(im.name) + '</div>' +
          '<div class="meta">' + esc(Common.fmtBytes(im.size)) + ' · ' + esc(path) +
            (im.mtime ? ' · ' + esc(fmtStamp(im.mtime)) : '') + '</div>' +
          '<div class="md5">md5 <span class="mono">' + esc(im.md5 || t('common.dash')) + '</span></div>' +
        '</div>' +
        '<span class="tag ' + (isRam ? 'ram' : 'ok') + '">' +
          esc(isRam ? t('flash.tag_ram') : t('flash.tag_persist')) + '</span>' +
        '<button type="button" class="btn" data-act="download" data-name="' + esc(im.name) + '">' +
          esc(t('flash.download')) + '</button>' +
        '<button type="button" class="btn btn-danger-out" data-act="delete" data-name="' + esc(im.name) + '"' +
          disDel + title + '>' + esc(t('flash.delete')) + '</button>' +
      '</div>';
    }).join('');
  }

  function loadImages(showToast) {
    if (imagesLoading) return Promise.resolve();
    imagesLoading = true;
    return API.get('/api/images').then(function (d) {
      imagesLoading = false;
      images = (d && d.images) || [];
      lastImagesCount = images.length;
      renderImages();
      renderReview();
      if (showToast) Common.toast(t('common.refreshed'));
    }, function (err) {
      imagesLoading = false;
      if (images === null) images = [];
      renderImages();
      renderReview();
      if (err && err.status === 401) return;
      if (showToast) Common.toast(apiErrText(err), 'err');
    });
  }

  /* ---------- review ---------- */
  function renderSteps(el, d, device) {
    d = d || {};
    if (!el) return;
    var st = d.state || 'precheck';
    var tgt = d.target || target || '—';
    var dry = !!d.dryrun;
    var step1 = st === 'precheck'
      ? { cls: 'now', ic: '■', text: t('flash.step1_now') }
      : { cls: (st === 'running' || st === 'verifying' || st === 'done') ? 'done' : 'pending',
          ic: (st === 'running' || st === 'verifying' || st === 'done') ? '✓' : '1',
          text: t('flash.step1') };
    var step2txt = dry ? t('flash.step2_dry') : t('flash.step2', { target: tgt });
    var step2;
    if (st === 'precheck') step2 = { cls: 'pending', ic: '2', text: step2txt };
    else if (st === 'running' || st === 'verifying') step2 = { cls: 'done', ic: '✓', text: step2txt };
    else if (st === 'done') step2 = { cls: 'done', ic: '✓', text: step2txt };
    else step2 = { cls: 'pending', ic: '2', text: step2txt };
    var step3txt = dry ? t('flash.step3_dry') : t('flash.step3');
    var step3 = st === 'verifying'
      ? { cls: 'now', ic: '■', text: step3txt }
      : (st === 'done' ? { cls: 'done', ic: '✓', text: step3txt } : { cls: 'pending', ic: '3', text: step3txt });
    var step4 = st === 'done'
      ? { cls: 'done', ic: '✓', text: t('flash.step4') }
      : { cls: 'pending', ic: '4', text: t('flash.step4') };
    var arr = [step1, step2, step3, step4];
    el.innerHTML = arr.map(function (s, i) {
      var ic = s.cls === 'done' ? '✓' : (s.cls === 'now' ? '■' : String(i + 1));
      return '<div class="vstep ' + s.cls + '"><span class="ic">' + esc(ic) + '</span>' + esc(s.text) + '</div>';
    }).join('');
    if (device && st === 'error') {
      /* keep the failure visible through result page */
    }
  }

  function selectedTargetRisk() {
    if (target === 'system') return 'high';
    if (target === 'recovery') return 'low';
    if (target === 'boot') return 'mid';
    return '';
  }

  function renderReview() {
    var li = Common.lockInfo(state || {});
    var reason = lockTitleReason();
    Array.prototype.forEach.call(document.querySelectorAll('#targets .target'), function (b) {
      b.classList.toggle('sel', b.getAttribute('data-t') === target);
      b.disabled = li.busy || upload.active;
      if (li.busy) b.title = reason; else b.removeAttribute('title');
    });
    Array.prototype.forEach.call(document.querySelectorAll('#modeSeg button'), function (b) {
      var on = b.getAttribute('data-m') === mode;
      b.classList.toggle('on', on);
      b.classList.toggle('dry', on && mode === 'dryrun');
      b.disabled = li.busy || upload.active;
    });
    var im = findImage(selectedImage);
    var imgTxt = im
      ? im.name + ' <span class="muted" style="font-weight:400">' + esc(im.path || (im.source === 'ram' ? '/images' : '/cache/images')) + '</span>'
      : esc(t('flash.no_image_selected'));
    var tgtTxt = target
      ? '<span class="mono">' + esc(target) + '</span>' +
        (check && check.part_size ? ' · ' + esc(t('flash.target_capacity', { size: Common.fmtBytes(check.part_size) })) : '')
      : esc(t('flash.no_target_selected'));
    var sizeVal = check && check.size !== undefined && check.size !== null && check.size > 0
      ? esc(Common.fmtBytes(check.size)) + ' <span class="ok-text" style="font-size:12px">' + esc(t('flash.size_ok')) + '</span>'
      : (im ? esc(Common.fmtBytes(im.size)) : '—');
    var md5Val = (check && check.md5) || (im && im.md5) || '';
    var md5Html = md5Val ? '<span class="mono">' + esc(md5Val) + '</span>' : '—';
    var modeHtml = mode === 'real'
      ? '<span class="warn-text">' + esc(t('flash.mode_real_val')) + '</span>'
      : esc(t('flash.mode_dry_val'));
    $('reviewRows').innerHTML =
      '<div class="rrow"><dt>' + esc(t('flash.row_image')) + '</dt><dd>' + imgTxt + '</dd></div>' +
      '<div class="rrow"><dt>' + esc(t('flash.row_target')) + '</dt><dd>' + tgtTxt + '</dd></div>' +
      '<div class="rrow"><dt>' + esc(t('flash.row_size')) + '</dt><dd>' + sizeVal + '</dd></div>' +
      '<div class="rrow"><dt>' + esc(t('flash.row_md5')) + '</dt><dd>' + md5Html + '</dd></div>' +
      '<div class="rrow"><dt>' + esc(t('flash.row_mode')) + '</dt><dd>' + modeHtml + '</dd></div>';

    var note = $('riskNote');
    if (target === 'system') {
      note.className = 'risk-note red';
      note.textContent = t('flash.risk_note_system');
    } else if (target) {
      note.className = 'risk-note';
      note.textContent = t('flash.risk_note_other', { target: target });
    } else {
      note.className = 'risk-note';
      note.textContent = t('flash.risk_note_pick');
    }

    var msg = $('checkMsg');
    if (checkError) {
      msg.classList.remove('hidden');
      msg.textContent = t('flash.check_failed') + '：' + checkError + ' ' + t('flash.check_failed_hint');
    } else if (check && check.ok) {
      msg.classList.remove('hidden');
      msg.className = 'zero-box';
      msg.textContent = t('flash.check_ok') + (check.risk ? ' · ' + t('flash.risk_label', { risk: t('flash.risk_' + check.risk) }) : '');
    } else {
      msg.classList.add('hidden');
      msg.textContent = '';
    }

    var btn = $('btnNextFlash');
    var ack = $('ackCheck');
    ack.disabled = li.busy || upload.active;
    btn.disabled = li.busy || upload.active || checkLoading;
    if (li.busy) btn.title = reason;
    else if (upload.active) btn.title = t('flash.wait_upload');
    else btn.removeAttribute('title');
    if (checkLoading) {
      btn.textContent = t('flash.checking');
    } else if (check && check.ok) {
      btn.textContent = t('flash.next_confirm');
      if (!ack.checked || li.busy || upload.active) btn.disabled = true;
    } else if (checkFailed) {
      btn.textContent = t('flash.recheck');
      if (!selectedImage || !target || li.busy || upload.active) btn.disabled = true;
    } else {
      btn.textContent = t('flash.next_review');
      if (!selectedImage || !target || li.busy || upload.active) btn.disabled = true;
    }
  }

  function resetCheck(clearAck) {
    check = null; checkFailed = false; checkError = ''; checkLoading = false;
    if (clearAck !== false) { var ack = $('ackCheck'); if (ack) ack.checked = false; }
  }

  function doCheck() {
    if (checkLoading) return;
    if (!selectedImage || !target) { Common.toast(t('flash.need_image_target')); return; }
    checkLoading = true; checkFailed = false; checkError = '';
    renderReview();
    API.post('/api/flash/check', { image: selectedImage, target: target }).then(function (d) {
      checkLoading = false;
      check = d || null;
      checkFailed = false;
      checkError = '';
      renderReview();
    }, function (err) {
      checkLoading = false;
      check = null;
      checkFailed = true;
      checkError = apiErrText(err);
      renderReview();
    });
  }

  function imageRowValue(rows, label, val, cls) {
    rows.push('<div class="drow"><dt>' + esc(label) + '</dt><dd' + (cls ? ' class="' + esc(cls) + '"' : '') + '>' + val + '</dd></div>');
  }

  function startFlash(real, dangerAck) {
    var body = { image: selectedImage, target: target, mode: real ? 'real' : 'dryrun', confirm: true };
    if (dangerAck) body.danger_ack = true;
    return API.post('/api/flash/start', body).then(function (res) {
      opStartedAt = Date.now();
      finishedAt = 0;
      recent = []; recentKeys = {};
      resultObj = null;
      activeOp = true;
      flashState = {
        state: (res && res.state) || 'precheck',
        percent: 0, written: 0, total: (check && check.size) || 0, speed: 0,
        image: (res && res.image) || selectedImage,
        target: (res && res.target) || target,
        dryrun: res && res.dryrun !== undefined ? !!res.dryrun : !real,
        opid: (res && res.opid) || '',
        owner: 'web', image_md5: (check && check.md5) || ((findImage(selectedImage) || {}).md5) || '',
        simulated: !real
      };
      showStage('progress');
      renderProgress();
      startOpPolling();
      Common.refreshStatus();
      return res;
    });
  }

  function openDangerConfirm() {
    var im = findImage(selectedImage), ck = check || {};
    var rows = [];
    imageRowValue(rows, t('flash.row_image'), esc(selectedImage));
    imageRowValue(rows, t('flash.row_target'), '<span class="mono">system</span>' + (ck.part_size ? ' · ' + esc(Common.fmtBytes(ck.part_size)) : ''));
    imageRowValue(rows, t('flash.row_md5'), '<span class="mono">' + esc(ck.md5 || (im && im.md5) || '—') + '</span>', 'mono');
    var body = '<p class="lead">' + esc(t('flash.danger_body')) + '</p>' +
      '<dl class="dinfo">' + rows.join('') + '</dl>';
    Common.dangerConfirm({
      kicker: t('flash.danger_kicker'), title: t('flash.danger_title'),
      body: body, ackText: t('flash.danger_ack'), holdText: t('flash.danger_hold'),
      busyText: t('flash.starting'),
      onConfirm: function (ctrl) {
        return startFlash(true, true).then(function () { ctrl.close(); });
      }
    });
  }

  function openFlashConfirm() {
    if (!check || !check.ok) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    var ack = $('ackCheck');
    if (!ack || !ack.checked) { Common.toast(t('flash.need_ack')); return; }
    var real = mode === 'real';
    var im = findImage(selectedImage) || {};
    var rows = [];
    imageRowValue(rows, t('flash.row_image'), esc(selectedImage) + ' <span class="muted">' + esc(im.path || (im.source === 'ram' ? '/images' : '/cache/images')) + '</span>');
    imageRowValue(rows, t('flash.row_target'), '<span class="mono">' + esc(target) + '</span>' +
      (check.part_size ? '（' + esc(t('flash.target_capacity', { size: Common.fmtBytes(check.part_size) })) + '）' : ''));
    imageRowValue(rows, t('flash.row_size'), esc(Common.fmtBytes(check.size || im.size || 0)));
    imageRowValue(rows, t('flash.row_md5'), '<span class="mono">' + esc(check.md5 || im.md5 || '—') + '</span>', 'mono');
    imageRowValue(rows, t('flash.row_mode'), real ? '<span class="warn-text">' + esc(t('flash.mode_real_val')) + '</span>' : esc(t('flash.mode_dry_val')));
    var body = '<p class="lead">' + esc(real ? t('flash.confirm_sub_real') : t('flash.confirm_sub_dry')) + '</p>' +
      '<dl class="dinfo">' + rows.join('') + '</dl>' +
      '<div class="conseq ' + (target === 'system' && real ? 'danger' : (real ? 'warn' : '')) + '"><b>' + esc(t('flash.confirm_conseq_title')) + '</b>' +
      esc(real ? t('flash.confirm_conseq_real', { target: target }) : t('flash.confirm_conseq_dry')) + '</div>';
    Common.confirmDialog({
      kicker: real ? t('flash.confirm_kicker') : t('flash.confirm_kicker_dry'),
      title: t(real ? 'flash.confirm_title' : 'flash.confirm_title_dry', { target: target }),
      tone: real ? (target === 'system' ? 'danger' : 'warn') : 'accent',
      body: body,
      confirmText: real ? t('flash.confirm_btn', { target: target }) : t('flash.confirm_btn_dry'),
      confirmStyle: real ? (target === 'system' ? 'danger' : 'warn') : 'accent',
      busyText: t('flash.starting'),
      dismissible: false,
      confirmDisabled: lockBusy(),
      confirmDisabledText: lockBusy() ? lockTitleReason() : '',
      onConfirm: function (ctrl) {
        if (real && target === 'system') {
          ctrl.close();
          openDangerConfirm();
          return;
        }
        return startFlash(real, false).then(function () { ctrl.close(); });
      }
    });
  }

  function openModeHelp() {
    var body = '<p class="lead">' + esc(t('flash.help_p1')) + '</p>' +
      '<p class="lead">' + esc(t('flash.help_p2')) + '</p>' +
      '<p class="lead">' + esc(t('flash.help_p3')) + '</p>' +
      '<div class="chips"><span class="chip">' + esc(t('flash.help_chip_cache')) + '</span>' +
      '<span class="chip">' + esc(t('flash.help_chip_ram')) + '</span></div>' +
      '<p class="dnote">' + esc(t('flash.help_p4')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('flash.help_kicker'), title: t('flash.help_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }

  /* ---------- upload ---------- */
  function clearUploadError() {
    var el = $('uploadError');
    el.classList.add('hidden');
    el.textContent = '';
  }
  function showUploadError(msg, hintKey) {
    var el = $('uploadError');
    el.classList.remove('hidden');
    el.classList.add('err-box');
    el.textContent = msg + (hintKey ? ' ' + t(hintKey) : '');
  }
  function updateUpProgress(loaded, total) {
    upload.loaded = loaded;
    if (total) upload.total = total;
    var tot = upload.total || (upload.file && upload.file.size) || 0;
    var pct = tot ? Math.min(100, Math.round(loaded / tot * 100)) : 0;
    var sec = Math.max(0.05, (Date.now() - upload.started) / 1000);
    var speed = loaded / sec;
    $('upPct').textContent = pct + '%';
    $('upBar').style.width = pct + '%';
    $('upDetail').textContent = t('flash.up_progress', {
      w: Common.fmtBytes(loaded), t: Common.fmtBytes(tot), s: Common.fmtBytes(speed)
    });
  }
  function applyLockUi() {
    var li = Common.lockInfo(state || {});
    var dis = li.busy || upload.active;
    var reason = lockTitleReason();
    Array.prototype.forEach.call(document.querySelectorAll('#destSeg button'), function (b) {
      b.disabled = dis;
      if (li.busy) b.title = reason; else b.removeAttribute('title');
    });
    var cf = $('chooseFileBtn');
    if (cf) {
      cf.disabled = dis;
      if (li.busy) cf.title = reason; else if (upload.active) cf.title = t('flash.wait_upload'); else cf.removeAttribute('title');
    }
    var dz = $('dropzone');
    if (dz) dz.style.opacity = dis ? '.6' : '';
  }
  function syncDest() {
    Array.prototype.forEach.call(document.querySelectorAll('#destSeg button'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-dest') === upload.dest);
    });
    renderSpace();
  }
  function startUpload(file, overwrite) {
    if (!file || upload.active) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    clearUploadError();
    var dest = upload.dest;
    upload.active = true;
    upload.file = file;
    upload.loaded = 0;
    upload.total = file.size || 0;
    upload.started = Date.now();
    $('upName').textContent = file.name;
    $('upRow').classList.remove('hidden');
    updateUpProgress(0, upload.total);
    renderReview();
    applyLockUi();
    var xhr = new XMLHttpRequest();
    upload.xhr = xhr;
    var url = '/api/images/upload?name=' + encodeURIComponent(file.name) +
      '&overwrite=' + (overwrite ? '1' : '0') + '&dest=' + encodeURIComponent(dest);
    xhr.open('POST', url, true);
    xhr.setRequestHeader('Content-Type', 'application/octet-stream');
    xhr.upload.onprogress = function (e) {
      if (upload.xhr !== xhr) return;
      updateUpProgress(e.loaded, e.total || upload.total);
    };
    xhr.onload = function () {
      if (upload.xhr !== xhr) return;
      upload.xhr = null;
      upload.active = false;
      var data = null;
      try { data = JSON.parse(xhr.responseText || 'null'); } catch (e) {}
      var status = xhr.status;
      $('upRow').classList.add('hidden');
      renderReview();
      applyLockUi();
      if (status >= 200 && status < 300 && data && data.ok) {
        upload.file = null;
        Common.toast(t('flash.upload_done_toast', { name: file.name }), 'ok');
        clearUploadError();
        loadImages(false).then(function () {
          if (findImage(file.name)) {
            selectedImage = file.name;
            resetCheck();
            renderImages();
            renderReview();
          }
        });
        return;
      }
      if (status === 401) { API.redirectLogin(); return; }
      if (status === 409 && data && data.error === 'exists' && !overwrite) {
        openOverwriteModal(file, dest);
        return;
      }
      var err = {
        status: status,
        error: (data && data.error) || (status === 0 ? 'network' : 'http-' + status),
        message: (data && data.message) || '', data: data
      };
      var base = apiErrText(err);
      if (err.error === 'no-space') showUploadError(base, 'flash.upload_no_space_hint');
      else if (err.error === 'no-memory') showUploadError(base, 'flash.upload_no_memory_hint');
      else showUploadError(base + ' ' + t('flash.upload_retry_hint'));
      if (status === 423) Common.refreshStatus();
    };
    xhr.onerror = function () {
      if (upload.xhr !== xhr) return;
      upload.xhr = null; upload.active = false;
      $('upRow').classList.add('hidden');
      renderReview(); applyLockUi();
      showUploadError(t('err.network') + ' ' + t('flash.upload_retry_hint'));
    };
    xhr.onabort = function () {
      if (upload.xhr !== xhr) return;
      upload.xhr = null; upload.active = false;
      $('upRow').classList.add('hidden');
      renderReview(); applyLockUi();
      Common.toast(t('flash.up_cancelled'));
    };
    try { xhr.send(file); } catch (e) {
      upload.xhr = null; upload.active = false;
      $('upRow').classList.add('hidden');
      renderReview(); applyLockUi();
      showUploadError(t('flash.upload_retry_hint'));
    }
  }
  function openOverwriteModal(file, dest) {
    var rows = Common.infoRows([
      [t('flash.row_image'), esc(file.name) + ' <span class="muted">' + esc(dest === 'ram' ? '/images' : '/cache/images') + '</span>'],
      [t('common.size'), esc(Common.fmtBytes(file.size || 0))],
      [t('flash.dest_label'), esc(dest === 'ram' ? t('flash.dest_ram') : t('flash.dest_cache'))],
      [t('common.md5'), esc(t('flash.overwrite_md5_na'))]
    ]);
    var body = '<p class="lead">' + esc(t('flash.overwrite_sub')) + '</p>' + rows +
      '<div class="conseq warn"><b>' + esc(t('flash.overwrite_conseq_title')) + '</b>' + esc(t('flash.overwrite_conseq')) + '</div>';
    Common.confirmDialog({
      kicker: t('flash.overwrite_kicker'), title: t('flash.overwrite_title', { name: file.name }),
      tone: 'warn', body: body,
      confirmText: t('flash.overwrite_btn'), confirmStyle: 'warn', busyText: t('common.busy'),
      dismissible: false, confirmDisabled: lockBusy(),
      confirmDisabledText: lockBusy() ? lockTitleReason() : '',
      onConfirm: function (ctrl) {
        ctrl.close();
        startUpload(file, true);
      }
    });
  }
  function handleFile(file) {
    if (!file) return;
    if (!/\.img$/i.test(file.name)) { Common.toast(t('flash.upload_bad_file'), 'err'); return; }
    if (!/^[A-Za-z0-9._-]+$/.test(file.name) || file.name.indexOf('..') >= 0) {
      Common.toast(t('err.bad-name'), 'err'); return;
    }
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    var stor = (state && state.storage) || {};
    var free = Number(stor.cache_free || 0);
    if (upload.dest === 'cache' && free > 0 && file.size > free) {
      var ram = Number(stor.ram_free || 0);
      var body = '<p class="lead">' + esc(t('flash.upload_too_large_cache_text', {
        size: Common.fmtBytes(file.size), free: Common.fmtBytes(free), ram: Common.fmtBytes(ram)
      })) + '</p>' +
        '<div class="conseq warn">' + esc(t('flash.upload_switch_ram_note')) + '</div>';
      Common.confirmDialog({
        kicker: t('flash.upload_dest_label_kicker'), title: t('flash.upload_too_large_cache_title'),
        tone: 'warn', body: body, confirmText: t('flash.upload_switch_ram'),
        confirmStyle: 'warn', dismissible: false,
        onConfirm: function (ctrl) {
          upload.dest = 'ram';
          syncDest();
          clearUploadError();
          ctrl.close();
          startUpload(file, false);
        }
      });
      return;
    }
    startUpload(file, false);
  }

  /* ---------- progress / result helpers ---------- */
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
  function noteFlashProgress(d) {
    var st = d.state || '';
    var pct = Math.round(Number(d.percent || 0));
    var w = Number(d.written || 0), tot = Number(d.total || 0);
    var tgt = d.target || target || '—';
    if (st === 'precheck') addRecent(t('flash.log_check_ok'), 'ok', 'precheck');
    else if (st === 'running') {
      if (d.dryrun) {
        addRecent(t('flash.log_write_dry') + ' · ' + pct + '%', '', 'rundry|' + pct);
      } else {
        addRecent(t('flash.log_write', {
          target: tgt, w: Common.fmtBytes(w), t: Common.fmtBytes(tot)
        }) + ' · ' + pct + '%', '', 'run|' + pct + '|' + tgt);
      }
      addRecent(t('flash.log_keep'), '', 'keep');
    } else if (st === 'verifying') {
      addRecent(t('flash.log_check_ok'), 'ok', 'precheck');
      addRecent(t('flash.log_write', {
        target: tgt, w: Common.fmtBytes(tot), t: Common.fmtBytes(tot)
      }), '', 'write-full');
      addRecent(t('flash.log_verify'), 'ok', 'verify');
      addRecent(t('flash.log_keep'), '', 'keep');
    }
  }
  function flashOwner() {
    if (flashState && flashState.owner) return flashState.owner;
    var li = Common.lockInfo(state || {});
    if (li.owner) return li.owner;
    return activeOp ? 'web' : '';
  }
  function ourActive() {
    return activeOp && !!flashState && activeState(flashState.state) && flashOwner() === 'web';
  }
  function renderProgress() {
    var d = flashState || {};
    var st = d.state || 'precheck';
    var pct = Math.min(100, Math.max(0, Number(d.percent || 0)));
    if (st === 'done') pct = 100;
    $('progTitle').textContent = d.dryrun
      ? t('flash.progress_web_dry_title', { target: d.target || '—' })
      : t('flash.progress_web_title', { target: d.target || '—' });
    $('progPct').textContent = Math.round(pct) + '%';
    $('progBar').style.width = pct + '%';
    $('progSub').textContent = t('flash.progress_sub', {
      image: d.image || '—', target: d.target || '—',
      mode: d.dryrun ? t('flash.mode_dry_short') : t('flash.mode_real_short')
    });
    $('statWritten').textContent = Common.fmtBytes(d.written || 0) + ' / ' +
      (d.total ? Common.fmtBytes(d.total) : '—');
    $('statSpeed').textContent = fmtSpeed(d.speed);
    $('statEta').textContent = fmtEta(d);
    renderSteps($('progSteps'), d, false);
    noteFlashProgress(d);
    renderRecentLines($('progRecent'), recent);
    var btn = $('btnCancelFlash');
    btn.disabled = !ourActive();
    if (!ourActive()) btn.title = t('flash.cancel_device'); else btn.removeAttribute('title');
  }
  function stopOpPolling() {
    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  }
  function startOpPolling() {
    stopOpPolling();
    pollOp();
    pollTimer = setInterval(pollOp, 800);
  }
  function pollOp() {
    if (pollBusy) return;
    pollBusy = true;
    API.get('/api/flash/status').then(function (d) {
      pollBusy = false;
      if (d) handleFlashStatus(d);
    }, function (err) {
      pollBusy = false;
      if (err && err.status === 401) return;
    });
  }
  function failNextHint(tok) {
    if (tok === 'verify-failed') return t('flash.fail_next_verify');
    if (tok === 'no-space') return t('flash.fail_next_space');
    if (tok === ['bad', 'boot', 'img'].join('-') || tok === 'image-format' || tok === 'too-large' || tok === 'empty') {
      return t('flash.fail_next_format');
    }
    return t('flash.fail_next_default');
  }
  function finalizeFlash(d) {
    finishedAt = Date.now();
    var st = d.state;
    var dry = !!d.dryrun;
    var imgMd5 = d.image_md5 || (check && check.md5) || ((findImage(d.image || selectedImage) || {}).md5) || '';
    var verify = d.verify_md5 || '';
    var badVerify = st === 'done' && !dry && (
      d.error === 'verify-failed' || d.error_token === 'verify-failed' ||
      (verify && imgMd5 && verify !== imgMd5)
    );
    var status = st === 'cancelled' ? 'cancelled' : (st === 'done' && !badVerify ? 'ok' : 'fail');
    var errTok = badVerify ? 'verify-failed' : (d.error_token || d.error || '');
    var reason = '';
    if (status === 'fail') {
      reason = (errTok && (API.tokenText(errTok) || t('flash.fail_generic'))) || d.message || t('flash.fail_generic');
    }
    if (status === 'ok') addRecent(dry ? t('flash.log_dry_done') : t('flash.log_done'), 'ok', 'final');
    else if (status === 'cancelled') addRecent(t(dry ? 'flash.log_cancel_dry' : 'flash.log_cancel'), '', 'final');
    else addRecent(t('flash.log_error', { reason: reason }), 'err', 'final');
    var dur = opStartedAt ? Math.max(0, (finishedAt - opStartedAt) / 1000) : 0;
    resultObj = {
      status: status, dryrun: dry, state: st,
      image: d.image || selectedImage, target: d.target || target,
      size: d.total || (check && check.size) || ((findImage(d.image || selectedImage) || {}).size) || 0,
      partSize: (check && check.part_size) || 0,
      imageMd5: imgMd5, verifyMd5: verify, error: errTok, reason: reason,
      duration: dur, finishedAt: finishedAt, recent: recent.slice(), message: d.message || ''
    };
    flashState = d;
    showResult(resultObj);
    showStage('result');
  }
  function handleFlashStatus(d) {
    if (!d) return;
    var st = d.state || 'idle';
    if (st === 'idle') {
      stopOpPolling();
      if (activeOp) {
        activeOp = false; flashState = null;
        showStage('main'); renderImages(); renderReview(); renderSpace();
      }
      return;
    }
    flashState = d;
    if (isTerminal(st)) {
      stopOpPolling();
      if (activeOp) {
        activeOp = false;
        finalizeFlash(d);
        Common.refreshStatus();
      } else if (!resultObj) {
        showStage('main'); renderImages(); renderReview(); renderSpace();
        Common.refreshStatus();
      }
      return;
    }
    if (!activeState(st)) return;
    var owner = d.owner || '';
    var isWeb = owner === 'web' || (activeOp && owner !== 'gui');
    if (isWeb) {
      if (!activeOp) { activeOp = true; opStartedAt = Date.now(); }
      renderProgress();
      if (stage !== 'progress') showStage('progress');
    } else {
      renderLocked(d, Common.lockInfo(state || {}));
      if (stage !== 'locked') showStage('locked');
    }
  }
  function renderLocked(d, li) {
    d = d || {};
    li = li || {};
    var pct = Math.min(100, Math.max(0, Number(d.percent || li.percent || 0)));
    if (pct <= 0 && li.percent) pct = Number(li.percent);
    var isFlash = li.state === 'flash' || (d.state && activeState(d.state));
    $('lockTitle').textContent = (isFlash && d.target)
      ? t('flash.device_title', { target: d.target })
      : t('flash.device_other_title');
    $('lockPct').textContent = Math.round(pct) + '%';
    $('lockBar').style.width = pct + '%';
    if (isFlash && d.image && d.target) {
      $('lockSub').textContent = t('flash.progress_sub', {
        image: d.image, target: d.target,
        mode: d.dryrun ? t('flash.mode_dry_short') : t('flash.mode_real_short')
      });
    } else {
      $('lockSub').textContent = Common.lockDetail(state || {}) || t('flash.locked_sub');
    }
    $('lockBanner').textContent = t('flash.locked_hint');
    if (isFlash && activeState(d.state)) renderSteps($('lockSteps'), d, true);
    else $('lockSteps').innerHTML = '';
    var arr = [];
    var now = Common.fmtTime(Date.now());
    if (isFlash && d.state) {
      if (d.state === 'precheck') arr.push({ time: now, text: t('flash.log_check_ok'), cls: 'ok' });
      if (d.state === 'running' || d.state === 'verifying') {
        arr.push({
          time: now,
          text: t('flash.log_write', {
            target: d.target || '—', w: Common.fmtBytes(d.written || 0), t: Common.fmtBytes(d.total || 0)
          }) + ' · ' + Math.round(pct) + '%',
          cls: ''
        });
        arr.push({ time: now, text: t('flash.log_verify'), cls: '' });
      }
    }
    if (!arr.length) arr.push({ time: now, text: Common.lockDetail(state || {}) || t('flash.locked_sub'), cls: '' });
    renderRecentLines($('lockRecent'), arr);
  }
  function showStage(name) {
    stage = name;
    var map = { main: 'flashMain', progress: 'flashProgress', locked: 'flashLocked', result: 'flashResult' };
    Object.keys(map).forEach(function (k) {
      var el = $(map[k]);
      if (el) el.classList.toggle('active', k === name);
    });
  }
  function showResult(r) {
    var head = $('resHead'), lines = $('resLines'), sum = $('resSummary'), acts = $('resActions');
    if (!head) return;
    var ok = r.status === 'ok';
    var cancel = r.status === 'cancelled';
    var iconOk = '<svg width="28" height="28" viewBox="0 0 48 48" fill="none" stroke="currentColor" stroke-width="4"><path d="M8 24l12 12L40 12"/></svg>';
    if (ok) {
      head.innerHTML = '<span class="big-ok">' + iconOk + '</span><div><h2>' +
        esc(r.dryrun ? t('flash.result_dry_title') : t('flash.result_ok_title')) + '</h2><p>' +
        esc(r.dryrun ? t('flash.result_dry_sub', { image: r.image, target: r.target })
          : t('flash.result_ok_sub', { image: r.image, target: r.target })) + '</p></div>';
    } else if (cancel) {
      var cancT = r.dryrun ? t('flash.result_cancel_dry_title') : t('flash.result_cancel_title');
      var cancS = r.dryrun ? t('flash.result_cancel_dry_sub') : t('flash.result_cancel_sub');
      head.innerHTML = '<span class="big-bad">!</span><div><h2>' + esc(cancT) +
        '</h2><p>' + esc(cancS) + '</p></div>';
    } else {
      head.innerHTML = '<span class="big-bad danger">!</span><div><h2>' + esc(t('flash.result_fail_title')) +
        '</h2><p>' + esc(t('flash.result_fail_sub', { reason: r.reason || t('flash.fail_generic') })) + '</p></div>';
    }
    function line(k, v, mono) {
      return '<div class="res-line"><span class="k">' + esc(k) + '</span><span class="v' +
        (mono ? ' mono' : '') + '">' + v + '</span></div>';
    }
    var h = '';
    h += line(t('flash.result_row_image'), esc(r.image || '—') +
      (r.size ? '（' + esc(Common.fmtBytes(r.size)) + '）' : ''));
    h += line(t('flash.result_row_target'), '<span class="mono">' + esc(r.target || '—') + '</span>' +
      (r.partSize ? '（' + esc(t('flash.target_capacity', { size: Common.fmtBytes(r.partSize) })) + '）' : ''));
    h += line(t('flash.result_row_md5'), esc(r.imageMd5 || '—'), true);
    if (ok) {
      var ver = r.dryrun ? t('flash.verify_dry') : t('flash.verify_ok');
      h += line(t('flash.result_row_verify'), '<span class="' + (r.dryrun ? 'muted' : 'ok-text') + '">' + esc(ver) + '</span>');
      h += line(t('flash.result_row_mode_dur'), esc(r.dryrun ? t('flash.mode_dry_short') : t('flash.mode_real_short')) +
        ' · ' + esc(t('flash.dur_sec', { n: (r.duration || 0).toFixed(1) })));
      h += line(t('flash.result_row_done_time'), esc(fmtDateTime(r.finishedAt)));
    } else if (cancel) {
      h += line(t('flash.result_row_state'), '<span class="warn-text">' + esc(r.dryrun ? t('flash.result_cancel_dry_title') : t('flash.result_cancel_title')) + '</span>');
      h += line(t('flash.result_row_done_time'), esc(fmtDateTime(r.finishedAt)));
    } else {
      h += line(t('flash.result_row_error'), '<span class="danger-text">' + esc(r.reason || t('flash.fail_generic')) + '</span>');
      h += line(t('flash.result_row_next'), esc(failNextHint(r.error)));
      h += line(t('flash.result_row_done_time'), esc(fmtDateTime(r.finishedAt)));
    }
    lines.innerHTML = h;
    renderRecentLines($('resRecent'), r.recent || []);

    var sh = '';
    if (ok) {
      sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.sum_check')) + '</b>：' +
        esc(r.partSize && r.size ? t('flash.sum_check_detail', { size: Common.fmtBytes(r.size), cap: Common.fmtBytes(r.partSize) }) : t('flash.sum_check')) + '</div></div>';
      sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.sum_write')) + '</b>：' +
        esc(r.dryrun ? t('flash.sum_write_dry') : t('flash.sum_write_detail', { target: r.target || '—' })) + '</div></div>';
      sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(r.dryrun ? t('flash.sum_dry') : t('flash.sum_verify')) + '</b>：' +
        esc(r.dryrun ? t('flash.sum_dry_detail') : t('flash.sum_verify_detail')) + '</div></div>';
      sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.sum_continue')) + '</b></div></div>';
      sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.sum_device')) + '</b>：' + esc(t('flash.sum_device_detail')) + '</div></div>';
    } else if (cancel) {
      if (r.dryrun) {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('flash.result_cancel_dry_title')) + '</b></div></div>';
        sh += '<div class="row"><span class="dotw"></span><div>' + esc(t('flash.result_cancel_dry_sub')) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.result_retry')) + '</b>：' + esc(t('flash.result_cancel_dry_next')) + '</div></div>';
      } else {
        sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('flash.result_cancel_title')) + '</b></div></div>';
        sh += '<div class="row"><span class="dotw"></span><div>' + esc(t('flash.result_cancel_sub')) + '</div></div>';
        sh += '<div class="row"><span class="dotg"></span><div><b>' + esc(t('flash.result_retry')) + '</b>：' + esc(t('flash.fail_next_default')) + '</div></div>';
      }
    } else {
      sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('flash.result_fail_title')) + '</b>：' + esc(r.reason || t('flash.fail_generic')) + '</div></div>';
      sh += '<div class="row"><span class="dotw"></span><div><b>' + esc(t('flash.result_row_next')) + '</b>：' + esc(failNextHint(r.error)) + '</div></div>';
    }
    sum.innerHTML = sh;

    var ah = '';
    if (ok) {
      ah += '<button type="button" class="btn" data-act="continue">' + esc(t('flash.result_continue')) + '</button>' +
        '<button type="button" class="btn" data-act="logs">' + esc(t('flash.result_logs')) + '</button>' +
        '<button type="button" class="btn btn-accent" data-act="reboot">' + esc(t('flash.result_reboot')) + '</button>';
    } else {
      ah += '<button type="button" class="btn btn-accent" data-act="continue">' + esc(t('flash.result_retry')) + '</button>' +
        '<button type="button" class="btn" data-act="logs">' + esc(t('flash.result_logs')) + '</button>';
    }
    acts.innerHTML = ah;
  }

  /* ---------- status / polling ---------- */
  function onStatus(st) {
    state = st;
    renderSpace();
    var li = Common.lockInfo(st);
    var sig = [li.busy, li.owner, li.state, li.op, upload.active].join('|');
    if (sig !== lockSig) {
      lockSig = sig;
      renderImages();
      renderReview();
    }
    applyLockUi();
    var fl = st.flash || {};
    if (activeOp && fl.state && isTerminal(fl.state)) {
      handleFlashStatus(fl);
    } else if (!activeOp && !resultObj) {
      if (li.busy) {
        if (li.state === 'flash' && fl.state && activeState(fl.state) && li.isWeb) {
          activeOp = true;
          opStartedAt = Date.now();
          flashState = fl;
          recent = []; recentKeys = {};
          showStage('progress');
          renderProgress();
          startOpPolling();
        } else if (li.state === 'flash' && fl.state && activeState(fl.state)) {
          flashState = fl;
          renderLocked(fl, li);
          showStage('locked');
          if (!pollTimer) startOpPolling();
        } else if (li.state === 'flash') {
          flashState = fl || null;
          renderLocked(fl || {}, li);
          showStage('locked');
          if (!pollTimer) startOpPolling();
        } else {
          flashState = null;
          renderLocked(null, li);
          showStage('locked');
          if (!pollTimer) startOpPolling();
        }
      } else if (stage === 'locked' || stage === 'progress') {
        if (!activeOp) { showStage('main'); renderImages(); renderReview(); renderSpace(); }
      }
    }
    if (!upload.active && st.storage && lastImagesCount !== null &&
        Number(st.storage.images_count || 0) !== lastImagesCount) {
      loadImages(false);
    }
  }

  /* ---------- init / events ---------- */
  Common.initShell({ page: 'flash', docTitleKey: 'flash.doc_title', onStatus: onStatus });
  I18N.onChange(function () {
    renderSpace();
    renderImages();
    renderReview();
    applyLockUi();
    if (stage === 'progress' && flashState) renderProgress();
    if (stage === 'locked') renderLocked(flashState, Common.lockInfo(state || {}));
    if (resultObj) showResult(resultObj);
  });

  Array.prototype.forEach.call(document.querySelectorAll('#destSeg button'), function (b) {
    b.addEventListener('click', function () {
      if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
      if (lockBusy()) { Common.toast(lockTitleReason()); return; }
      upload.dest = b.getAttribute('data-dest') === 'ram' ? 'ram' : 'cache';
      syncDest();
    });
  });
  $('chooseFileBtn').addEventListener('click', function (e) {
    e.stopPropagation();
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    $('fileInput').click();
  });
  $('dropzone').addEventListener('click', function (e) {
    if (e.target && e.target.closest && e.target.closest('button')) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    $('fileInput').click();
  });
  $('fileInput').addEventListener('change', function () {
    var f = this.files && this.files[0];
    this.value = '';
    if (f) handleFile(f);
  });
  ['dragenter', 'dragover'].forEach(function (ev) {
    $('dropzone').addEventListener(ev, function (e) {
      e.preventDefault(); e.stopPropagation();
      if (!lockBusy() && !upload.active) $('dropzone').classList.add('over');
    });
  });
  ['dragleave', 'dragend'].forEach(function (ev) {
    $('dropzone').addEventListener(ev, function (e) {
      e.preventDefault(); e.stopPropagation();
      $('dropzone').classList.remove('over');
    });
  });
  $('dropzone').addEventListener('drop', function (e) {
    e.preventDefault(); e.stopPropagation();
    $('dropzone').classList.remove('over');
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    var f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (f) handleFile(f);
  });
  $('upCancelBtn').addEventListener('click', function () {
    if (upload.xhr) { try { upload.xhr.abort(); } catch (e) {} }
  });
  $('refreshImgsBtn').addEventListener('click', function () {
    loadImages(true);
  });
  $('imgList').addEventListener('click', function (e) {
    var btn = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (btn) {
      if (btn.disabled) return;
      var name = btn.getAttribute('data-name');
      var im = findImage(name);
      if (!im) return;
      var act = btn.getAttribute('data-act');
      if (act === 'download') {
        triggerDownload('/api/images/' + encodeURIComponent(name) + '/download');
      } else if (act === 'delete') {
        openDeleteModal(im);
      }
      return;
    }
    var row = e.target.closest ? e.target.closest('.img-row') : null;
    if (!row) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    var nm = row.getAttribute('data-name');
    if (nm && nm !== selectedImage) {
      selectedImage = nm;
      resetCheck();
      renderImages();
      renderReview();
    }
  });
  function openDeleteModal(im) {
    var body = '<p class="lead">' + esc(t('flash.delete_sub')) + '</p>' +
      Common.infoRows([
        [t('flash.delete_obj'), esc(im.name) + ' <span class="muted">' + esc(im.path || (im.source === 'ram' ? '/images' : '/cache/images')) + '</span>'],
        [t('common.size'), esc(Common.fmtBytes(im.size))],
        [t('common.md5'), '<span class="mono">' + esc(im.md5 || '—') + '</span>']
      ]) +
      '<div class="conseq danger"><b>' + esc(t('flash.delete_conseq_title')) + '</b>' +
      esc(t('flash.delete_conseq', { size: Common.fmtBytes(im.size) })) + '</div>';
    Common.confirmDialog({
      kicker: t('flash.delete_kicker'), title: t('flash.delete_title', { name: im.name }),
      tone: 'danger', body: body,
      confirmText: t('flash.delete_btn'), confirmStyle: 'danger', busyText: t('common.busy'),
      dismissible: false, confirmDisabled: lockBusy(),
      confirmDisabledText: lockBusy() ? lockTitleReason() : '',
      onConfirm: function (ctrl) {
        return API.del('/api/images/' + encodeURIComponent(im.name)).then(function () {
          ctrl.close();
          Common.toast(t('flash.deleted'), 'ok');
          if (selectedImage === im.name) { selectedImage = ''; resetCheck(); }
          loadImages(false);
          Common.refreshStatus();
        });
      }
    });
  }
  $('targets').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('.target') : null;
    if (!b || b.disabled) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    var tg = b.getAttribute('data-t');
    if (tg !== target) {
      target = tg;
      resetCheck();
      renderReview();
    }
  });
  $('modeSeg').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button') : null;
    if (!b || b.disabled) return;
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    mode = b.getAttribute('data-m') === 'real' ? 'real' : 'dryrun';
    renderReview();
  });
  $('ackCheck').addEventListener('change', renderReview);
  $('btnReset').addEventListener('click', function () {
    selectedImage = ''; target = ''; mode = 'dryrun';
    resetCheck();
    clearUploadError();
    renderImages();
    renderReview();
  });
  $('btnNextFlash').addEventListener('click', function () {
    if (lockBusy()) { Common.toast(lockTitleReason()); return; }
    if (upload.active) { Common.toast(t('flash.wait_upload')); return; }
    if (check && check.ok) openFlashConfirm();
    else doCheck();
  });
  $('modeHelpBtn').addEventListener('click', openModeHelp);
  $('uploadHelpBtn').addEventListener('click', openModeHelp);
  Array.prototype.forEach.call(document.querySelectorAll('[data-lock-help]'), function (b) {
    b.addEventListener('click', Common.openLockHelp);
  });
  $('btnCancelFlash').addEventListener('click', function () {
    if (!ourActive()) { Common.toast(t('flash.cancel_device')); return; }
    Common.confirmDialog({
      kicker: t('flash.cancel_confirm_kicker'), title: t('flash.cancel_confirm_title'),
      tone: 'warn', body: '<div class="conseq warn">' + esc(t('flash.cancel_confirm_text')) + '</div>',
      confirmText: t('flash.cancel_confirm_btn'), confirmStyle: 'danger', busyText: t('common.busy'),
      dismissible: false,
      onConfirm: function (ctrl) {
        return API.post('/api/flash/cancel', {}).then(function (d) {
          ctrl.close();
          var merged = Object.assign({}, flashState || {}, d || {}, { state: (d && d.state) || 'cancelled' });
          handleFlashStatus(merged);
        }, function (err) {
          if (err && err.status === 409) { ctrl.close(); pollOp(); return; }
          throw err;
        });
      }
    });
  });
  $('resActions').addEventListener('click', function (e) {
    var b = e.target.closest ? e.target.closest('button[data-act]') : null;
    if (!b) return;
    var act = b.getAttribute('data-act');
    if (act === 'logs') { location.href = '/logs'; return; }
    if (act === 'reboot') { Common.openRebootConfirm(); return; }
    if (act === 'continue') {
      resultObj = null;
      flashState = null;
      activeOp = false;
      stopOpPolling();
      showStage('main');
      renderImages();
      renderReview();
      renderSpace();
      loadImages(false);
      Common.refreshStatus();
    }
  });

  renderSpace();
  renderImages();
  renderReview();
  applyLockUi();
  loadImages(false);
  if (Common.getState()) onStatus(Common.getState());
})();

