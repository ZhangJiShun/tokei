// 豆包额度页脚本（doubaowork-quota.js）的行为测试。运行：node --test tests/test_doubaowork_quota_js.cjs
const { test } = require('node:test');
const [assert, fs, path, vm] = ['node:assert/strict', 'node:fs', 'node:path', 'node:vm'].map(require);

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

const windowsResponse = () => {
  const limits = [
    { window_type: 1, used_percent: 0, start_time: 0, end_time: 0, less_than_one_percent: false },
    { window_type: 2, used_percent: 20, start_time: 1800000000000, end_time: 1800604800000, less_than_one_percent: false },
  ];
  return { code: 0, data: { window_limit_section: { window_limit_groups: [{ feature_group: 'general', window_limits: limits }] } } };
};
const firstGroup = (raw) => raw.data.window_limit_section.window_limit_groups[0];

function balanceResponse() {
  const topItems = [
    { display_name: '小豆体验套餐', category: 1, used_amount: '0', total_amount: '7,200', used_percent: 0,
      end_time: 1798256400000, time_type: 2, user_id: 'synthetic-id' },
    { display_name: '活动赠送额度', category: 3, used_amount: '57', total_amount: '200', used_percent: 28.5,
      end_time: 1796874780000, time_type: 2 },
  ];
  const summaries = [
    { category: 1, title: '套餐', remaining_amount: '7,200' },
    { category: 3, title: '赠送', remaining_amount: '7,243' },
  ];
  const overview = { total_remaining_amount: '14,443', summaries, top_items: topItems, has_more: true };
  return { code: 0, data: { member_info: { hasActiveSubscription: false }, quota_balance_overview: overview } };
}

// 每个场景是一个以标题为键的函数，文件末尾统一交给 node:test 执行
const scenarios = {
  '官方响应只投影精确百分比，不带身份也不带原始载荷': () => {
    const raw = windowsResponse();
    raw.data.token = 'synthetic-token';
    firstGroup(raw).window_limits[0].user_id = 'synthetic-id';

    const snapshot = project(raw);
    const [fiveHour, weekly] = snapshot.windows;
    assert.deepEqual([fiveHour.used_percent, weekly.used_percent], [0, 20]);
    assert.equal(weekly.end_time_ms - weekly.start_time_ms, 7 * 24 * 3600 * 1000);
    assert.doesNotMatch(JSON.stringify(snapshot), /synthetic/);
    assert.equal(Object.hasOwn(snapshot, 'tokens'), false);
  },

  '读不到的计数和说不清归属的额度池，不会被当成 0': () => {
    assert.equal(project({ code: 0, data: {} }), null);

    const twoGroups = windowsResponse();
    const section = twoGroups.data.window_limit_section;
    section.window_limit_groups.push(section.window_limit_groups[0]);
    assert.equal(project(twoGroups), null);

    section.window_limit_groups = [{ feature_group: 'enterprise', window_limits: [] }];
    assert.equal(project(twoGroups), null);
  },

  '百分比不合法就整体拒绝，「不足 1%」的标记原样保留': () => {
    [null, '20', true, -1, 101, NaN, Infinity].forEach((bad) => {
      const raw = windowsResponse();
      firstGroup(raw).window_limits[0].used_percent = bad;
      assert.equal(project(raw), null, `used_percent=${String(bad)} 应被拒绝`);
    });
    const tiny = windowsResponse();
    firstGroup(tiny).window_limits[0].less_than_one_percent = true;
    assert.equal(project(tiny).windows[0].less_than_one_percent, true);
  },

  '观察器忽略别的域名，只转发成功的概览响应里最少的那部分': async () => {
    const calls = [];
    const response = { ok: true, clone: () => ({ text: async () => JSON.stringify(windowsResponse()) }) };
    const { page, posts } = fakePage({ fetch: (...args) => { calls.push(args); return Promise.resolve(response); } });
    installInto(page);

    const options = { method: 'POST', body: '{}' };
    const returned = await page.fetch(OVERVIEW_PATH, options);
    await nextTick();
    assert.equal(returned, response, '原始响应要原样交还给页面');
    assert.equal(calls[0][1], options, '请求参数不能被改动');
    assert.deepEqual([posts.length, posts[0].snapshot.windows[1].used_percent], [1, 20]);

    await page.fetch('https://unrelated.example' + OVERVIEW_PATH, options);
    await nextTick();
    assert.equal(posts.length, 1, '别的域名的同路径请求不能上报');
  },

  '无关页面和内嵌框架里，观察器不装': () => {
    const untouched = () => {};
    const foreignLocations = [
      { protocol: 'http:', hostname: 'www.doubao.com' },
      { protocol: 'https:', hostname: 'www.doubao.com.unrelated.example' },
    ];
    foreignLocations.forEach((location) => {
      assert.equal(installInto({ location, fetch: untouched }).fetch, untouched);
    });
    const embedded = installInto({ location: { protocol: 'https:', hostname: 'www.doubao.com' }, fetch: untouched, top: {} });
    assert.equal(embedded.fetch, untouched);
  },

  'XHR 观察只转发有效的额度数据，请求本身和请求体不动': () => {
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
    assert.deepEqual([xhr.opened[0], xhr.sent], ['POST', '{}']);
    assert.equal(posts.length, 1);
    assert.equal(posts[0].snapshot.windows[1].used_percent, 20);
  },

  'unauthenticated responses and login redirects report login_required': async () => {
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
  },

  'quota packages (free trial / gifts) project balance without identity': () => {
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
  },

  'package amounts accept 万 and reject junk instead of guessing zero': () => {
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
  },

  'subscription windows and packages can coexist': () => {
    const raw = windowsResponse();
    raw.data.quota_balance_overview = balanceResponse().data.quota_balance_overview;
    const snapshot = project(raw);
    assert.equal(snapshot.windows.length, 2);
    assert.equal(snapshot.balance.total, 14443);
  },
};
for (const [title, run] of Object.entries(scenarios)) test(title, run);
