/* Nura Recovery Web - same-origin API client and error mapping */
(function () {
  'use strict';

  function canonicalToken(tok) {
    if (!tok) return '';
    if (tok === ['bad', 'boot', 'img'].join('-')) return 'image-format';
    return tok;
  }
  function tokenText(tok) {
    if (!tok) return '';
    tok = canonicalToken(tok);
    var key = 'err.' + tok;
    if (window.I18N) {
      var s = window.I18N.t(key, null, '');
      if (s && s !== key) return s;
    }
    return '';
  }

  function ApiError(status, data, path) {
    var tok = (data && data.error) || (status === 0 ? 'network' : 'http-' + status);
    this.name = 'ApiError';
    this.status = status;
    this.error = tok;
    this.path = path || '';
    this.data = data || null;
    this.lock = (data && data.lock) || null;
    this.remaining = data && typeof data.remaining === 'number' ? data.remaining : null;
    this.retryAfter = data && typeof data.retry_after === 'number' ? data.retry_after : null;
    this.message = tokenText(tok) || (data && data.message) || tokenText('generic');
  }
  ApiError.prototype = Object.create(Error.prototype);
  ApiError.prototype.constructor = ApiError;

  function redirectLogin() {
    var p = location.pathname;
    if (p === '/login' || p === '/login.html') return;
    location.replace('/login');
  }

  function errorText(err, opts) {
    opts = opts || {};
    if (!err) return tokenText('generic');
    var tok = err.error || '';
    var t = window.I18N ? window.I18N.t.bind(window.I18N) : function (k, v) { return (v && v._) || ''; };
    if (tok === 'bad-pin') {
      if (typeof err.remaining === 'number' && err.remaining > 0) {
        return t('login.bad_pin', { n: err.remaining });
      }
      return t('login.bad_pin_nonum');
    }
    if (tok === 'rate-limited') {
      if (typeof err.retryAfter === 'number' && err.retryAfter > 0) {
        return t('login.rate', { n: err.retryAfter });
      }
      return t('login.rate_wait');
    }
    if (tok === 'pin-unavailable') return t('login.pin_unavailable');
    if (tok === 'network' || err.status === 0) return t('err.network');
    var mapped = tokenText(tok);
    if (mapped) return mapped;
    if (opts.status && err.status) return t('err.http', { code: err.status });
    return (err.data && err.data.message) || t('err.generic');
  }

  function buildRequest(method, path, opts) {
    opts = opts || {};
    var headers = Object.assign({ 'Accept': 'application/json' }, opts.headers || {});
    var init = {
      method: method,
      headers: headers,
      credentials: 'same-origin',
      cache: 'no-store'
    };
    if (opts.body !== undefined && opts.body !== null) {
      if (opts.raw) {
        init.body = opts.body;
        if (opts.contentType) headers['Content-Type'] = opts.contentType;
      } else {
        headers['Content-Type'] = 'application/json';
        init.body = JSON.stringify(opts.body);
      }
    }
    if (opts.signal) init.signal = opts.signal;
    return init;
  }

  function request(method, path, opts) {
    opts = opts || {};
    var init = buildRequest(method, path, opts);
    return fetch(path, init).then(function (res) {
      var ct = (res.headers && res.headers.get('content-type')) || '';
      var parse;
      if (ct.indexOf('application/json') >= 0) {
        parse = res.json().catch(function () { return null; });
      } else if (opts.expectText) {
        parse = res.text().then(function (txt) { return { ok: res.ok, text: txt }; });
      } else {
        parse = res.text().then(function (txt) {
          try { return JSON.parse(txt); } catch (e) { return { ok: res.ok, text: txt }; }
        });
      }
      return parse.then(function (data) {
        if (!res.ok || (data && data.ok === false)) {
          var err = new ApiError(res.status, data, path);
          if (res.status === 401 && opts.redirectOn401 !== false && path !== '/api/session') {
            redirectLogin();
          }
          throw err;
        }
        return data;
      });
    }, function (e) {
      if (e && e.name === 'AbortError') throw e;
      throw new ApiError(0, null, path);
    });
  }

  window.API = {
    ApiError: ApiError,
    request: request,
    get: function (path, opts) {
      return request('GET', path, opts);
    },
    post: function (path, body, opts) {
      return request('POST', path, Object.assign({ body: body === undefined ? {} : body }, opts || {}));
    },
    put: function (path, body, opts) {
      return request('PUT', path, Object.assign({ body: body === undefined ? {} : body }, opts || {}));
    },
    del: function (path, opts) {
      return request('DELETE', path, opts);
    },
    tokenText: tokenText,
    errorText: errorText,
    redirectLogin: redirectLogin
  };
})();
