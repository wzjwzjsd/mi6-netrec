/* Nura Recovery Web - login page */
(function () {
  'use strict';
  var t = function (k, v) { return window.I18N.t(k, v); };
  var row = document.getElementById('pinRow');
  var errBox = document.getElementById('loginErr');
  var errText = document.getElementById('loginErrText');
  var btn = document.getElementById('loginBtn');
  var btnLabel = document.getElementById('loginBtnLabel');
  var helpBtn = document.getElementById('helpBtn');
  var langBtn = document.getElementById('langBtn');
  var themeBtn = document.getElementById('themeBtn');
  var factAddr = document.getElementById('factAddr');
  var inputs = [];
  var submitting = false;
  var cooldownUntil = 0;
  var cooldownTimer = null;
  var cooldownInterval = null;

  if (factAddr) factAddr.textContent = location.origin;

  function buildPins() {
    for (var i = 0; i < 6; i++) {
      var inp = document.createElement('input');
      inp.className = 'pin-box';
      inp.type = 'text';
      inp.inputMode = 'numeric';
      inp.maxLength = 1;
      inp.autocomplete = 'one-time-code';
      inp.setAttribute('aria-label', t('login.pin_aria') + ' ' + (i + 1));
      (function (idx, el) {
        el.addEventListener('input', function () {
          var v = (el.value || '').replace(/\D/g, '');
          if (v.length > 1) v = v.slice(-1);
          el.value = v;
          el.classList.toggle('filled', !!v);
          clearError();
          if (v && idx < 5) inputs[idx + 1].focus();
        });
        el.addEventListener('keydown', function (e) {
          if (e.key === 'Backspace') {
            if (!el.value && idx > 0) {
              e.preventDefault();
              inputs[idx - 1].value = '';
              inputs[idx - 1].classList.remove('filled');
              inputs[idx - 1].focus();
            }
          } else if (e.key === 'ArrowLeft' && idx > 0) {
            e.preventDefault(); inputs[idx - 1].focus();
          } else if (e.key === 'ArrowRight' && idx < 5) {
            e.preventDefault(); inputs[idx + 1].focus();
          } else if (e.key === 'Enter') {
            e.preventDefault(); submit();
          }
        });
        el.addEventListener('paste', function (e) {
          e.preventDefault();
          var txt = (e.clipboardData && e.clipboardData.getData('text')) || '';
          var digits = txt.replace(/\D/g, '');
          if (!digits) return;
          var start = digits.length >= 6 ? 0 : idx;
          for (var j = 0; j < 6; j++) {
            var ch = j >= start ? digits.charAt(j - start) : '';
            inputs[j].value = ch;
            inputs[j].classList.toggle('filled', !!ch);
          }
          clearError();
          var next = Math.min(5, start + digits.length);
          inputs[next].focus();
        });
        el.addEventListener('focus', function () { try { el.select(); } catch (e2) {} });
      })(i, inp);
      inputs.push(inp);
      row.appendChild(inp);
    }
  }

  function pinValue() {
    return inputs.map(function (i) { return i.value; }).join('');
  }
  function clearError() {
    errBox.classList.remove('show', 'info');
    errText.textContent = '';
  }
  function showError(msg, info) {
    errText.textContent = msg;
    errBox.classList.toggle('info', !!info);
    errBox.classList.add('show');
  }
  function clearPins() {
    inputs.forEach(function (i) { i.value = ''; i.classList.remove('filled'); });
  }
  function focusFirstEmpty() {
    for (var i = 0; i < inputs.length; i++) {
      if (!inputs[i].value) { inputs[i].focus(); return; }
    }
    inputs[5].focus();
  }
  function setInputsDisabled(dis) {
    inputs.forEach(function (i) { i.disabled = !!dis; });
  }
  function setBusy(dis, label) {
    submitting = !!dis;
    btn.disabled = !!dis;
    setInputsDisabled(dis);
    if (dis) {
      btn.innerHTML = '<span class="spin"></span><span>' + Common.esc(label || t('login.submitting')) + '</span>';
    } else {
      btn.innerHTML = '<span>' + Common.esc(t('login.submit')) + '</span>' +
        '<svg width="18" height="18" viewBox="0 0 48 48" fill="none" stroke="currentColor" stroke-width="3" aria-hidden="true"><path d="M10 24h28M28 14l10 10-10 10"/></svg>';
      btnLabel = document.getElementById('loginBtnLabel');
    }
  }
  function stopCooldownTimer() {
    if (cooldownInterval) { clearInterval(cooldownInterval); cooldownInterval = null; }
  }
  function startCooldown(sec) {
    sec = Number(sec) || 30;
    cooldownUntil = Date.now() + sec * 1000;
    stopCooldownTimer();
    function tick() {
      var left = Math.ceil((cooldownUntil - Date.now()) / 1000);
      if (left <= 0) {
        stopCooldownTimer();
        cooldownUntil = 0;
        clearError();
        setBusy(false);
        focusFirstEmpty();
        return;
      }
      setInputsDisabled(true);
      btn.disabled = true;
      btn.innerHTML = '<span>' + Common.esc(t('login.rate', { n: left })) + '</span>';
      showError(t('login.rate', { n: left }), true);
    }
    tick();
    cooldownInterval = setInterval(tick, 500);
  }
  function submit() {
    if (submitting || cooldownUntil > Date.now()) return;
    var pin = pinValue();
    if (!/^\d{6}$/.test(pin)) {
      showError(t('login.incomplete'));
      focusFirstEmpty();
      return;
    }
    clearError();
    setBusy(true, t('login.submitting'));
    API.post('/api/session', { pin: pin }, { redirectOn401: false }).then(function () {
      location.replace('/');
    }, function (err) {
      setBusy(false);
      clearPins();
      if (err && err.error === 'rate-limited') {
        startCooldown(err.retryAfter || 30);
        return;
      }
      if (err && err.error === 'bad-pin') {
        showError(API.errorText(err));
      } else if (err && err.error === 'pin-unavailable') {
        showError(t('login.pin_unavailable'));
      } else if (err && (err.status === 0 || err.error === 'network')) {
        showError(t('login.network'));
      } else {
        showError(API.errorText(err, { status: true }));
      }
      focusFirstEmpty();
    });
  }

  buildPins();
  btn.addEventListener('click', submit);
  langBtn.addEventListener('click', function () { I18N.toggleLang(); });
  themeBtn.addEventListener('click', function () { Common.toggleTheme(); });
  helpBtn.addEventListener('click', openHelp);
  I18N.onChange(function () {
    document.title = t('login.doc_title');
    clearError();
    if (cooldownUntil > Date.now()) {
      var left = Math.ceil((cooldownUntil - Date.now()) / 1000);
      showError(t('login.rate', { n: left }), true);
    }
    if (!submitting && cooldownUntil <= Date.now()) setBusy(false);
    btnLabel = document.getElementById('loginBtnLabel');
    inputs.forEach(function (inp, i) {
      inp.setAttribute('aria-label', t('login.pin_aria') + ' ' + (i + 1));
    });
  });

  function openHelp() {
    var body =
      '<p class="txt" style="margin-bottom:8px"><b>' + Common.esc(t('login.help_how')) + '</b>' + Common.esc(t('login.help_how_text')) + '</p>' +
      '<p class="txt" style="margin-bottom:8px"><b>' + Common.esc(t('login.help_when')) + '</b>' + Common.esc(t('login.help_when_text')) + '</p>' +
      '<p class="txt" style="margin-bottom:8px"><b>' + Common.esc(t('login.help_reconnect')) + '</b>' + Common.esc(t('login.help_reconnect_text')) + '</p>' +
      '<p class="txt">' + Common.esc(t('login.help_http')) + '</p>';
    Common.openModal({
      tone: 'accent', kicker: t('login.help_kicker'), title: t('login.help_title'), body: body,
      actions: [{ label: t('common.understand'), value: 'close', style: 'accent' }],
      onAction: function (v, ctrl) { ctrl.close(); }
    });
  }

  document.title = t('login.doc_title');
  Common.applyTheme(Common.detectTheme());
  API.get('/api/session', { redirectOn401: false }).then(function (d) {
    if (d && d.authenticated) { location.replace('/'); return; }
    focusFirstEmpty();
  }, function () { focusFirstEmpty(); });
})();
