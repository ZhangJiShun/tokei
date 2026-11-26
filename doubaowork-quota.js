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

  /** 会员套餐的「5 小时 / 每周」窗口（剩余 %）。没有这一段返回 []，格式不对返回 null。 */
  function projectWindows(data) {
    const groups = data?.window_limit_section?.window_limit_groups;
    if (!Array.isArray(groups)) return [];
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
    return windows;
  }

  /** 官网把点数写成数字或「7,200」「1.2万」这样的字符串；认不出来就是 null（不当成 0）。 */
  function amount(value) {
    if (typeof value === "number") return Number.isFinite(value) && value >= 0 && value < 1e13 ? value : null;
    if (typeof value !== "string") return null;
    const text = value.replace(/[,\s]/g, "");
    const match = /^(\d+(?:\.\d+)?)(万|亿)?$/.exec(text);
    if (!match) return null;
    const scaled = Number(match[1]) * (match[2] === "亿" ? 1e8 : match[2] === "万" ? 1e4 : 1);
    return Number.isFinite(scaled) && scaled < 1e13 ? scaled : null;
  }

  /** 额度包（免费体验 / 创作额度包 / 活动赠送）：`quota_balance_overview`。只取点数、名称和到期时间。 */
  function projectBalance(data) {
    const overview = data?.quota_balance_overview;
    if (!overview || typeof overview !== "object") return null;
    const summaries = [];
    for (const value of Array.isArray(overview.summaries) ? overview.summaries.slice(0, 8) : []) {
      const remaining = amount(value?.remaining_amount);
      if (Number.isSafeInteger(value?.category) && remaining !== null) {
        summaries.push({category: value.category, remaining});
      }
    }
    const items = [];
    for (const value of Array.isArray(overview.top_items) ? overview.top_items.slice(0, 20) : []) {
      if (!value || typeof value !== "object") continue;
      const name = typeof value.display_name === "string" ? value.display_name.trim().slice(0, 40) : "";
      const end = Number.isSafeInteger(value.end_time) && value.end_time > 0 && value.end_time <= 32503680000000
        ? value.end_time : 0;
      const p = value.used_percent;
      items.push({
        name,
        category: Number.isSafeInteger(value.category) ? value.category : 0,
        used: amount(value.used_amount),
        total: amount(value.total_amount),
        used_percent: typeof p === "number" && Number.isFinite(p) && p >= 0 && p <= 100 ? p : null,
        end_time_ms: end,
        time_type: Number.isSafeInteger(value.time_type) ? value.time_type : 0,
      });
    }
    const total = amount(overview.total_remaining_amount);
    if (total === null && !items.length) return null;
    return {total, summaries, items, has_more: overview.has_more === true};
  }

  function project(body) {
    if (!body || typeof body !== "object") return null;
    if (isLoginRequiredBody(body)) return loginRequiredSnapshot();
    if (body.code !== 0 || !body.data || typeof body.data !== "object") return null;
    const windows = projectWindows(body.data);
    const balance = projectBalance(body.data);
    if (!balance && (!windows || !windows.length)) return null;
    const snapshot = {version: 1, status: "connected", updated: Math.floor(Date.now() / 1000),
      windows: windows || []};
    if (balance) snapshot.balance = balance;
    return snapshot;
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
    const signature = snapshot.status + ":" + JSON.stringify(snapshot.windows) + JSON.stringify(snapshot.balance || null);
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
