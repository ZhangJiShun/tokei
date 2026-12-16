/* 只旁观豆包官方的额度响应，把精简后的读数交给本机；登录凭据和原始响应都留在网页里，不外传。 */
(function (root) {
  "use strict";

  const ALLOWED_HOSTS = new Set(["www.doubao.com", "doubao.com"]);
  const OVERVIEW_PATH = "/alice/commerce/sale/subscription/overview/";
  const NONCE = "__TOKEI_DOUBAO_NONCE__";
  const MAX_BODY_CHARS = 131072;
  const MAX_TIME_MS = 32503680000000; // 3000-01-01，超过就当数据不可信
  const WINDOW_TYPES = [1, 2];        // 1 = 当前时段，2 = 7 天

  const nowSeconds = () => Math.floor(Date.now() / 1000);
  const isPercent = v => typeof v === "number" && Number.isFinite(v) && v >= 0 && v <= 100;

  function loginRequiredSnapshot() {
    return {version: 1, status: "login_required", updated: nowSeconds(), windows: []};
  }

  // ---- 判断「没登录」 ----

  const LOGIN_MESSAGE = new RegExp([
    "未登录", "请先?登录", "需要登录", "登录已过期", "会话已过期",
    "not\\s+logged\\s+in", "not\\s+login", "login\\s+required", "unauthoriz",
    "unauthenticat", "session\\s+expired", "token\\s+expired",
  ].join("|"), "i");

  function bodyMeansLoggedOut(body) {
    if (!body || typeof body !== "object" || body.code === 0) return false;
    if ([401, 403].includes(body.code) || [401, 403].includes(body.status_code)) return true;
    const text = [body.msg, body.message, body.error, body.err_msg, body.detail]
      .filter(v => typeof v === "string").join(" ");
    return LOGIN_MESSAGE.test(text);
  }

  function pointsToLogin(url) {
    try {
      const {pathname} = new URL(String(url), root.location.href);
      return /\/(login|signin|sign-in|passport|auth)(\/|$)/i.test(pathname);
    } catch (_) {
      return false;
    }
  }

  // ---- 把响应裁成需要的最小字段 ----

  /** 会员套餐的「当前时段 / 7 天」窗口。没有这一段返回 []；结构不对返回 null。 */
  function pickWindows(data) {
    const groups = data?.window_limit_section?.window_limit_groups;
    if (!Array.isArray(groups)) return [];
    const general = groups.filter(g => g?.feature_group === "general");
    if (general.length !== 1 || !Array.isArray(general[0].window_limits)) return null;
    const picked = [];
    for (const item of general[0].window_limits) {
      if (!item || !WINDOW_TYPES.includes(item.window_type)) continue;
      const {used_percent: used, start_time: start, end_time: end} = item;
      const badTimes = !Number.isSafeInteger(start) || !Number.isSafeInteger(end) ||
        start < 0 || end < 0 || (end > 0 && (end < start || end > MAX_TIME_MS));
      if (!isPercent(used) || badTimes || typeof item.less_than_one_percent !== "boolean" ||
          picked.some(w => w.window_type === item.window_type)) return null;
      picked.push({window_type: item.window_type, used_percent: used,
        start_time_ms: start, end_time_ms: end, less_than_one_percent: item.less_than_one_percent});
    }
    return picked;
  }

  /** 官网的点数可能是数字，也可能是「7,200」「1.2万」这样的文字；认不出就返回 null，绝不当成 0。 */
  function parseAmount(value) {
    if (typeof value === "number") {
      return Number.isFinite(value) && value >= 0 && value < 1e13 ? value : null;
    }
    if (typeof value !== "string") return null;
    const m = /^(\d+(?:\.\d+)?)(万|亿)?$/.exec(value.replace(/[,\s]/g, ""));
    if (!m) return null;
    const unit = m[2] === "亿" ? 1e8 : m[2] === "万" ? 1e4 : 1;
    const result = Number(m[1]) * unit;
    return Number.isFinite(result) && result < 1e13 ? result : null;
  }

  /** 额度包（体验包 / 创作额度包 / 活动赠送）：只留点数、名称和到期时间。 */
  function pickBalance(data) {
    const overview = data?.quota_balance_overview;
    if (!overview || typeof overview !== "object") return null;

    const summaries = [];
    const rawSummaries = Array.isArray(overview.summaries) ? overview.summaries.slice(0, 8) : [];
    for (const entry of rawSummaries) {
      const remaining = parseAmount(entry?.remaining_amount);
      if (Number.isSafeInteger(entry?.category) && remaining !== null) {
        summaries.push({category: entry.category, remaining});
      }
    }

    const items = [];
    const rawItems = Array.isArray(overview.top_items) ? overview.top_items.slice(0, 20) : [];
    for (const entry of rawItems) {
      if (!entry || typeof entry !== "object") continue;
      const endOk = Number.isSafeInteger(entry.end_time) && entry.end_time > 0 &&
        entry.end_time <= MAX_TIME_MS;
      items.push({
        name: typeof entry.display_name === "string" ? entry.display_name.trim().slice(0, 40) : "",
        category: Number.isSafeInteger(entry.category) ? entry.category : 0,
        used: parseAmount(entry.used_amount),
        total: parseAmount(entry.total_amount),
        used_percent: isPercent(entry.used_percent) ? entry.used_percent : null,
        end_time_ms: endOk ? entry.end_time : 0,
        time_type: Number.isSafeInteger(entry.time_type) ? entry.time_type : 0,
      });
    }

    const total = parseAmount(overview.total_remaining_amount);
    if (total === null && !items.length) return null;
    return {total, summaries, items, has_more: overview.has_more === true};
  }

  /** 响应 → 读数；不是可用的响应返回 null。 */
  function project(body) {
    if (!body || typeof body !== "object") return null;
    if (bodyMeansLoggedOut(body)) return loginRequiredSnapshot();
    if (body.code !== 0 || !body.data || typeof body.data !== "object") return null;
    const windows = pickWindows(body.data);
    const balance = pickBalance(body.data);
    if (!balance && (!windows || !windows.length)) return null;
    const snapshot = {version: 1, status: "connected", updated: nowSeconds(), windows: windows || []};
    if (balance) snapshot.balance = balance;
    return snapshot;
  }

  // 在 Node 里被测试脚本引用时，只导出 project，不挂任何页面钩子。
  if (typeof document === "undefined" && typeof module === "object" && module.exports) {
    module.exports = {project};
    return;
  }

  // ---- 页面里的旁观器：只在豆包的 https 顶层页面里启用 ----

  if (root.location?.protocol !== "https:" || !ALLOWED_HOSTS.has(root.location.hostname) ||
      root !== root.top) return;

  function isOverviewRequest(url) {
    try {
      const target = new URL(String(url), root.location.href);
      return target.origin === root.location.origin && target.pathname === OVERVIEW_PATH;
    } catch (_) {
      return false;
    }
  }

  let lastSent = "";
  function send(snapshot) {
    if (!snapshot) return;
    const fingerprint = snapshot.status + ":" + JSON.stringify(snapshot.windows) +
      JSON.stringify(snapshot.balance || null);
    if (fingerprint === lastSent) return;
    lastSent = fingerprint;
    const message = {nonce: NONCE, snapshot};
    const handler = root.webkit?.messageHandlers?.tokeiDoubaoQuota;
    if (handler) {
      handler.postMessage(message);
    } else {
      // 没有原生消息通道时，借一次会被原生导航回调拦下的跳转传出去，不会真的发网络请求。
      root.location.href = "https://tokei.invalid/doubaowork-quota#" +
        encodeURIComponent(JSON.stringify(message));
    }
  }

  if (pointsToLogin(root.location.href)) send(loginRequiredSnapshot());

  const realFetch = root.fetch;
  if (typeof realFetch === "function") {
    root.fetch = function () {
      const pending = realFetch.apply(this, arguments);
      const first = arguments[0];
      if (isOverviewRequest(typeof first === "string" || first instanceof URL ? first : first?.url)) {
        pending.then(response => {
          if ([401, 403].includes(response.status) ||
              (response.redirected && pointsToLogin(response.url))) {
            send(loginRequiredSnapshot());
            return;
          }
          if (!response.ok) return;
          return response.clone().text().then(text => {
            if (text.length <= MAX_BODY_CHARS) send(project(JSON.parse(text)));
          });
        }).catch(() => {});
      }
      return pending;
    };
  }

  const XHR = root.XMLHttpRequest;
  if (XHR?.prototype) {
    const watched = new WeakSet();
    const realOpen = XHR.prototype.open;
    const realSend = XHR.prototype.send;
    XHR.prototype.open = function (method, url) {
      watched.delete(this);
      if (isOverviewRequest(url)) watched.add(this);
      return realOpen.apply(this, arguments);
    };
    XHR.prototype.send = function () {
      if (watched.has(this)) {
        this.addEventListener("load", function () {
          try {
            if ([401, 403].includes(this.status) ||
                (this.responseURL && pointsToLogin(this.responseURL))) {
              send(loginRequiredSnapshot());
              return;
            }
            if (this.status < 200 || this.status >= 300) return;
            if (this.responseType === "json") {
              send(project(this.response));
            } else if ((!this.responseType || this.responseType === "text") &&
                       this.responseText.length <= MAX_BODY_CHARS) {
              send(project(JSON.parse(this.responseText)));
            }
          } catch (_) {}
        }, {once: true});
      }
      return realSend.apply(this, arguments);
    };
  }
})(globalThis);
