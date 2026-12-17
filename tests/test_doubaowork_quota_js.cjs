// 豆包额度页脚本（doubaowork-quota.js）的行为测试。运行：node --test tests/test_doubaowork_quota_js.cjs
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SOURCE = fs.readFileSync(path.join(__dirname, '..', 'doubaowork-quota.js'), 'utf8');
const GLOBALS = { Date, URL, Set, Number, WeakSet };
const OVERVIEW_PATH = '/alice/commerce/sale/subscription/overview/';
const QUOTA_PAGE = 'https://www.doubao.com/member/quota-management';

// 在隔离的上下文里跑一遍脚本；带 module 时取出导出的 project()，带 globalThis 时模拟浏览器页面。
const exported = (() => {
  const mod = { exports: {} };
  vm.runInNewContext(SOURCE, { module: mod, globalThis: {}, ...GLOBALS });
  return mod.exports;
})();
const { project } = exported;

function installInto(page) {
  page.top = page.top ?? page;
  vm.runInNewContext(SOURCE, { globalThis: page, ...GLOBALS });
  return page;
}

/** 一个假的豆包页面，收到的消息都记在 posts 里。 */
function fakePage({ href = QUOTA_PAGE, ...rest } = {}) {
  const posts = [];
  const url = new URL(href);
  const page = {
    location: { protocol: url.protocol, hostname: url.hostname, origin: url.origin, href },
    webkit: { messageHandlers: { tokeiDoubaoQuota: { postMessage: (message) => posts.push(message) } } },
    ...rest,
  };
  return { page, posts };
}

const nextTick = () => new Promise((resolve) => setImmediate(resolve));

function windowsResponse() {
  const limits = [
    { window_type: 1, used_percent: 0, start_time: 0, end_time: 0, less_than_one_percent: false },
    { window_type: 2, used_percent: 20, start_time: 1800000000000, end_time: 1800604800000, less_than_one_percent: false },
  ];
  return { code: 0, data: { window_limit_section: { window_limit_groups: [{ feature_group: 'general', window_limits: limits }] } } };
}
const firstGroup = (raw) => raw.data.window_limit_section.window_limit_groups[0];

function balanceResponse() {
  return {
    code: 0,
    data: {
      member_info: { hasActiveSubscription: false },
      quota_balance_overview: {
        total_remaining_amount: '14,443',
        summaries: [
          { category: 1, title: '套餐', remaining_amount: '7,200' },
          { category: 3, title: '赠送', remaining_amount: '7,243' },
        ],
        top_items: [
          { display_name: '小豆体验套餐', category: 1, used_amount: '0', total_amount: '7,200', used_percent: 0,
            end_time: 1798256400000, time_type: 2, user_id: 'synthetic-id' },
          { display_name: '活动赠送额度', category: 3, used_amount: '57', total_amount: '200', used_percent: 28.5,
            end_time: 1796874780000, time_type: 2 },
        ],
        has_more: true,
      },
    },
  };
}

test('official response projects exact percentages and never identity or raw payload', () => {
  const raw = windowsResponse();
  raw.data.token = 'synthetic-token';
  firstGroup(raw).window_limits[0].user_id = 'synthetic-id';

  const snapshot = project(raw);
  const [first, second] = snapshot.windows;
  assert.equal(first.used_percent, 0);
  assert.equal(second.used_percent, 20);
  assert.equal(second.end_time_ms - second.start_time_ms, 604800000);
  assert.ok(!JSON.stringify(snapshot).includes('synthetic'));
  assert.ok(!Object.hasOwn(snapshot, 'tokens'));
});

test('missing counters and ambiguous quota pools never become zero', () => {
  assert.equal(project({ code: 0, data: {} }), null);

  const duplicated = windowsResponse();
  const groups = duplicated.data.window_limit_section.window_limit_groups;
  groups.push(groups[0]);
  assert.equal(project(duplicated), null);

  duplicated.data.window_limit_section.window_limit_groups = [{ feature_group: 'enterprise', window_limits: [] }];
  assert.equal(project(duplicated), null);
});

test('reject malformed percentages and preserve less-than-one semantics', () => {
  for (const bad of [null, '20', true, -1, 101, NaN, Infinity]) {
    const raw = windowsResponse();
    firstGroup(raw).window_limits[0].used_percent = bad;
    assert.equal(project(raw), null, `used_percent=${String(bad)} 应被拒绝`);
  }
  const raw = windowsResponse();
  firstGroup(raw).window_limits[0].less_than_one_percent = true;
  assert.equal(project(raw).windows[0].less_than_one_percent, true);
});

test('observer ignores other origins and only forwards a minimal successful overview response', async () => {
  const calls = [];
  const response = { ok: true, clone: () => ({ text: async () => JSON.stringify(windowsResponse()) }) };
  const { page, posts } = fakePage({ fetch: (...args) => { calls.push(args); return Promise.resolve(response); } });
  installInto(page);

  const options = { method: 'POST', body: '{}' };
  const returned = await page.fetch(OVERVIEW_PATH, options);
  await nextTick();
  assert.equal(returned, response, '原始响应要原样交还给页面');
  assert.equal(calls[0][1], options, '请求参数不能被改动');
  assert.equal(posts.length, 1);
  assert.equal(posts[0].snapshot.windows[1].used_percent, 20);

  await page.fetch('https://unrelated.example' + OVERVIEW_PATH, options);
  await nextTick();
  assert.equal(posts.length, 1, '别的域名的同路径请求不能上报');
});

test('observer never runs on unrelated pages or embedded frames', () => {
  const untouched = () => {};
  for (const location of [
    { protocol: 'http:', hostname: 'www.doubao.com' },
    { protocol: 'https:', hostname: 'www.doubao.com.unrelated.example' },
  ]) {
    const page = installInto({ location, fetch: untouched });
    assert.equal(page.fetch, untouched);
  }
  const embedded = installInto({ location: { protocol: 'https:', hostname: 'www.doubao.com' }, fetch: untouched, top: {} });
  assert.equal(embedded.fetch, untouched);
});

test('XHR observation forwards only valid quota data without changing request or body', () => {
  class FakeXHR {
    open(...args) { this.opened = args; }
    addEventListener(_event, callback) { this.listener = callback; }
    send(body) { this.sent = body; }
    finish() {
      this.status = 200;
      this.responseType = 'json';
      this.response = windowsResponse();
      this.listener?.call(this);
    }
  }
  const { page, posts } = fakePage({ XMLHttpRequest: FakeXHR });
  installInto(page);

  const xhr = new page.XMLHttpRequest();
  xhr.open('POST', OVERVIEW_PATH, true);
  xhr.send('{}');
  xhr.finish();
  assert.equal(xhr.opened[0], 'POST');
  assert.equal(xhr.sent, '{}');
  assert.equal(posts.length, 1);
  assert.equal(posts[0].snapshot.windows[1].used_percent, 20);
});

test('unauthenticated responses and login redirects report login_required', async () => {
  const rejections = [
    { code: 401, msg: 'unauthorized' },
    { code: 10001, msg: '用户未登录' },
    { code: 1, message: 'login required' },
  ];
  for (const body of rejections) {
    const snapshot = project(body);
    assert.equal(snapshot.status, 'login_required');
    assert.equal(snapshot.windows.length, 0);
  }

  const viaFetch = fakePage({ fetch: () => Promise.resolve({ ok: false, status: 401 }) });
  installInto(viaFetch.page);
  await viaFetch.page.fetch(OVERVIEW_PATH);
  await nextTick();
  assert.equal(viaFetch.posts.length, 1);
  assert.equal(viaFetch.posts[0].snapshot.status, 'login_required');

  const onLoginPage = fakePage({ href: 'https://www.doubao.com/login?next=/member/quota-management' });
  installInto(onLoginPage.page);
  assert.equal(onLoginPage.posts.length, 1);
  assert.equal(onLoginPage.posts[0].snapshot.status, 'login_required');
});

test('quota packages (free trial / gifts) project balance without identity', () => {
  const snapshot = project(balanceResponse());
  const { balance } = snapshot;
  assert.equal(snapshot.status, 'connected');
  assert.equal(snapshot.windows.length, 0);
  assert.equal(balance.total, 14443);
  assert.equal(JSON.stringify(balance.summaries), JSON.stringify([{ category: 1, remaining: 7200 }, { category: 3, remaining: 7243 }]));
  assert.equal(balance.items[1].name, '活动赠送额度');
  assert.equal(balance.items[1].used, 57);
  assert.equal(balance.items[1].total, 200);
  assert.equal(balance.items[0].end_time_ms, 1798256400000);
  assert.equal(balance.has_more, true);
  assert.ok(!JSON.stringify(snapshot).includes('synthetic'));
});

test('package amounts accept 万 and reject junk instead of guessing zero', () => {
  const raw = balanceResponse();
  const overview = raw.data.quota_balance_overview;
  overview.total_remaining_amount = '1.2万';
  overview.top_items[0].used_amount = 'abc';
  overview.top_items[0].used_percent = 'x';

  const { balance } = project(raw);
  assert.equal(balance.total, 12000);
  assert.equal(balance.items[0].used, null);
  assert.equal(balance.items[0].used_percent, null);

  raw.data.quota_balance_overview = { total_remaining_amount: 'n/a', top_items: [] };
  assert.equal(project(raw), null);
});

test('subscription windows and packages can coexist', () => {
  const raw = windowsResponse();
  raw.data.quota_balance_overview = balanceResponse().data.quota_balance_overview;
  const snapshot = project(raw);
  assert.equal(snapshot.windows.length, 2);
  assert.equal(snapshot.balance.total, 14443);
});
