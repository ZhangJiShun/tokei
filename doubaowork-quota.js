/* Observe only official quota responses. Credentials and raw responses stay in the webview. */
(function (root) {
  "use strict";
  const hosts = new Set(["www.doubao.com", "doubao.com"]);
  const endpoint = "/alice/commerce/sale/subscription/overview/";
  const nonce = "__TOKEI_DOUBAO_NONCE__";

  function loginRequiredSnapshot() {
    return {version: 1, status: "login_required", updated: Math.floor(Date.now() / 1000), windows: []};
  }

  function isLoginRequiredBody(body) {
    if (!body || typeof body !== "object" || body.code === 0) return false;
    if (body.code === 401 || body.code === 403 ||
        body.status_code === 401 || body.status_code === 403) {
      return true;
    }
    const msg = [body.msg, body.message, body.error, body.err_msg, body.detail]
      .filter(v => typeof v === "string").join(" ");
    return /未登录|请先?登录|需要登录|登录已过期|会话已过期|not\s+logged\s+in|not\s+login|login\s+required|unauthoriz|unauthenticat|session\s+expired|token\s+expired/i.test(msg);
  }

  function isLoginUrl(url) {
    try {
      const parsed = new URL(String(url), root.location.href);
      return /\/(login|signin|sign-in|passport|auth)(\/|$)/i.test(parsed.pathname);
    } catch (_) { return false; }
  }

  function project(body) {
    if (!body || typeof body !== "object") return null;
    if (isLoginRequiredBody(body)) return loginRequiredSnapshot();
    if (body.code !== 0) return null;
    const groups = body.data?.window_limit_section?.window_limit_groups;
    if (!Array.isArray(groups)) return null;
    const general = groups.filter(g => g?.feature_group === "general");
    if (general.length !== 1 || !Array.isArray(general[0].window_limits)) return null;
    const windows = [];
    for (const value of general[0].window_limits) {
      if (!value || ![1, 2].includes(value.window_type)) continue;
      const p = value.used_percent;
      const start = value.start_time, end = value.end_time;
      if (typeof p !== "number" || !Number.isFinite(p) || p < 0 || p > 100 ||
          !Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < 0 ||
          (end > 0 && (end < start || end > 32503680000000)) ||
          typeof value.less_than_one_percent !== "boolean" ||
          windows.some(w => w.window_type === value.window_type)) return null;
      windows.push({window_type: value.window_type, used_percent: p,
        start_time_ms: start, end_time_ms: end,
        less_than_one_percent: value.less_than_one_percent});
    }
    if (!windows.length) return null;
    return {version: 1, status: "connected", updated: Math.floor(Date.now() / 1000), windows};
  }

  if (typeof document === "undefined" && typeof module === "object" && module.exports) {
    module.exports = {project};
    return;
  }
  if (root.location?.protocol !== "https:" || !hosts.has(root.location.hostname) ||
      root !== root.top) return;

  function matches(url) {
    try {
      const parsed = new URL(String(url), root.location.href);
      return parsed.origin === root.location.origin && parsed.pathname === endpoint;
    } catch (_) { return false; }
  }
  let last = "";
  function publishSnapshot(snapshot) {
    if (!snapshot) return;
    const signature = snapshot.status + ":" + JSON.stringify(snapshot.windows);
    if (signature === last) return;
    last = signature;
    const message = {nonce, snapshot};
    if (root.webkit?.messageHandlers?.tokeiDoubaoQuota) {
      root.webkit.messageHandlers.tokeiDoubaoQuota.postMessage(message);
    } else {
      // The native navigation callback cancels this URL before any network request.
      root.location.href = "https://tokei.invalid/doubaowork-quota#" +
        encodeURIComponent(JSON.stringify(message));
    }
  }
  function publish(body) {
    publishSnapshot(project(body));
  }
  if (isLoginUrl(root.location.href)) {
    publishSnapshot(loginRequiredSnapshot());
  }
  const originalFetch = root.fetch;
  if (typeof originalFetch === "function") {
    root.fetch = function () {
      const promise = originalFetch.apply(this, arguments);
      const input = arguments[0];
      if (matches(typeof input === "string" || input instanceof URL ? input : input?.url)) {
        promise.then(response => {
          if (response.status === 401 || response.status === 403 ||
              (response.redirected && isLoginUrl(response.url))) {
            publishSnapshot(loginRequiredSnapshot());
            return;
          }
          if (!response.ok) return;
          return response.clone().text().then(text => {
            if (text.length <= 131072) publish(JSON.parse(text));
          });
        }).catch(() => {});
      }
      return promise;
    };
  }
  const XHR = root.XMLHttpRequest;
  if (XHR?.prototype) {
    const targets = new WeakSet();
    const open = XHR.prototype.open, send = XHR.prototype.send;
    XHR.prototype.open = function (method, url) {
      targets.delete(this);
      if (matches(url)) targets.add(this);
      return open.apply(this, arguments);
    };
    XHR.prototype.send = function () {
      if (targets.has(this)) this.addEventListener("load", function () {
        try {
          if (this.status === 401 || this.status === 403 ||
              (this.responseURL && isLoginUrl(this.responseURL))) {
            publishSnapshot(loginRequiredSnapshot());
            return;
          }
          if (this.status < 200 || this.status >= 300) return;
          if (this.responseType === "json") publish(this.response);
          else if ((!this.responseType || this.responseType === "text") &&
                   this.responseText.length <= 131072) publish(JSON.parse(this.responseText));
        } catch (_) {}
      }, {once: true});
      return send.apply(this, arguments);
    };
  }
})(globalThis);
