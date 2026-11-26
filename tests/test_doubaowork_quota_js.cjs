const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const script = fs.readFileSync(require('node:path').join(__dirname, '..', 'doubaowork-quota.js'), 'utf8');
const mod = {exports: {}};
vm.runInNewContext(script, {module: mod, globalThis: {}, Date, URL, Set, Number, WeakSet});
const {project} = mod.exports;
function fixture() {
  return {code: 0, data: {window_limit_section: {window_limit_groups: [{feature_group: 'general', window_limits: [
    {window_type: 1, used_percent: 0, start_time: 0, end_time: 0, less_than_one_percent: false},
    {window_type: 2, used_percent: 20, start_time: 1800000000000, end_time: 1800604800000,
      less_than_one_percent: false}]}]}}};
}
test('official response projects exact percentages and never identity or raw payload', () => {
  const raw = fixture();
  raw.data.token = 'synthetic-token';
  raw.data.window_limit_section.window_limit_groups[0].window_limits[0].user_id = 'synthetic-id';
  const value = project(raw);
  assert.equal(value.windows[0].used_percent, 0);
  assert.equal(value.windows[1].used_percent, 20);
  assert.equal(value.windows[1].end_time_ms - value.windows[1].start_time_ms, 604800000);
  assert.equal(JSON.stringify(value).includes('synthetic'), false);
  assert.equal(Object.hasOwn(value, 'tokens'), false);
});
test('missing counters and ambiguous quota pools never become zero', () => {
  assert.equal(project({code: 0, data: {}}), null);
  const raw = fixture();
  raw.data.window_limit_section.window_limit_groups.push(raw.data.window_limit_section.window_limit_groups[0]);
  assert.equal(project(raw), null);
  raw.data.window_limit_section.window_limit_groups = [{feature_group: 'enterprise', window_limits: []}];
  assert.equal(project(raw), null);
});
test('reject malformed percentages and preserve less-than-one semantics', () => {
  for (const value of [null, '20', true, -1, 101, NaN, Infinity]) {
    const raw = fixture();
    raw.data.window_limit_section.window_limit_groups[0].window_limits[0].used_percent = value;
    assert.equal(project(raw), null);
  }
  const raw = fixture();
  raw.data.window_limit_section.window_limit_groups[0].window_limits[0].less_than_one_percent = true;
  assert.equal(project(raw).windows[0].less_than_one_percent, true);
});
test('observer ignores other origins and only forwards a minimal successful overview response', async () => {
  const posts = [], calls = [];
  const response = {ok: true, clone: () => ({text: async () => JSON.stringify(fixture())})};
  const originalFetch = function (...args) {calls.push(args); return Promise.resolve(response);};
  const browser = {location: {protocol: 'https:', hostname: 'www.doubao.com', origin: 'https://www.doubao.com',
    href: 'https://www.doubao.com/member/quota-management'}, fetch: originalFetch,
    webkit: {messageHandlers: {tokeiDoubaoQuota: {postMessage: v => posts.push(v)}}}};
  browser.top = browser;
  vm.runInNewContext(script, {globalThis: browser, Date, URL, Set, Number, WeakSet});
  const options = {method: 'POST', body: '{}'};
  const returned = await browser.fetch('/alice/commerce/sale/subscription/overview/', options);
  await new Promise(r => setImmediate(r));
  assert.equal(returned, response);
  assert.equal(calls[0][1], options);
  assert.equal(posts.length, 1);
  assert.equal(posts[0].snapshot.windows[1].used_percent, 20);
  await browser.fetch('https://unrelated.example/alice/commerce/sale/subscription/overview/', options);
  await new Promise(r => setImmediate(r));
  assert.equal(posts.length, 1);
});
test('observer never runs on unrelated pages or embedded frames', () => {
  for (const location of [
    {protocol: 'http:', hostname: 'www.doubao.com'},
    {protocol: 'https:', hostname: 'www.doubao.com.unrelated.example'},
  ]) {
    const original = () => {};
    const browser = {location, fetch: original};
    browser.top = browser;
    vm.runInNewContext(script, {globalThis: browser, Date, URL, Set, Number, WeakSet});
    assert.equal(browser.fetch, original);
  }
  const original = () => {};
  const frame = {location: {protocol: 'https:', hostname: 'www.doubao.com'}, fetch: original, top: {}};
  vm.runInNewContext(script, {globalThis: frame, Date, URL, Set, Number, WeakSet});
  assert.equal(frame.fetch, original);
});
test('XHR observation forwards only valid quota data without changing request or body', () => {
  const posts = [];
  class XHR {
    open(...args) {this.opened = args;}
    addEventListener(event, callback) {this.listener = callback;}
    send(body) {this.sent = body;}
    complete() {this.status = 200; this.responseType = 'json'; this.response = fixture(); this.listener?.call(this);}
  }
  const browser = {location: {protocol: 'https:', hostname: 'www.doubao.com', origin: 'https://www.doubao.com',
    href: 'https://www.doubao.com/member/quota-management'}, XMLHttpRequest: XHR,
    webkit: {messageHandlers: {tokeiDoubaoQuota: {postMessage: value => posts.push(value)}}}};
  browser.top = browser;
  vm.runInNewContext(script, {globalThis: browser, Date, URL, Set, Number, WeakSet});
  const xhr = new XHR();
  xhr.open('POST', '/alice/commerce/sale/subscription/overview/', true);
  xhr.send('{}');
  xhr.complete();
  assert.equal(xhr.opened[0], 'POST');
  assert.equal(xhr.sent, '{}');
  assert.equal(posts.length, 1);
  assert.equal(posts[0].snapshot.windows[1].used_percent, 20);
});
test('unauthenticated responses and login redirects report login_required', async () => {
  for (const body of [
    {code: 401, msg: 'unauthorized'},
    {code: 10001, msg: '用户未登录'},
    {code: 1, message: 'login required'},
  ]) {
    const snapshot = project(body);
    assert.equal(snapshot.status, 'login_required');
    assert.equal(snapshot.windows.length, 0);
  }

  const fetchPosts = [];
  const browser = {
    location: {protocol: 'https:', hostname: 'www.doubao.com', origin: 'https://www.doubao.com',
      href: 'https://www.doubao.com/member/quota-management'},
    fetch: () => Promise.resolve({ok: false, status: 401}),
    webkit: {messageHandlers: {tokeiDoubaoQuota: {postMessage: v => fetchPosts.push(v)}}},
  };
  browser.top = browser;
  vm.runInNewContext(script, {globalThis: browser, Date, URL, Set, Number, WeakSet});
  await browser.fetch('/alice/commerce/sale/subscription/overview/');
  await new Promise(r => setImmediate(r));
  assert.equal(fetchPosts.length, 1);
  assert.equal(fetchPosts[0].snapshot.status, 'login_required');

  const redirectPosts = [];
  const loginBrowser = {
    location: {protocol: 'https:', hostname: 'www.doubao.com', origin: 'https://www.doubao.com',
      href: 'https://www.doubao.com/login?next=/member/quota-management'},
    webkit: {messageHandlers: {tokeiDoubaoQuota: {postMessage: v => redirectPosts.push(v)}}},
  };
  loginBrowser.top = loginBrowser;
  vm.runInNewContext(script, {globalThis: loginBrowser, Date, URL, Set, Number, WeakSet});
  assert.equal(redirectPosts.length, 1);
  assert.equal(redirectPosts[0].snapshot.status, 'login_required');
});
function balanceFixture() {
  return {code: 0, data: {member_info: {hasActiveSubscription: false}, quota_balance_overview: {
    total_remaining_amount: '14,443',
    summaries: [{category: 1, title: '套餐', remaining_amount: '7,200'},
                {category: 3, title: '赠送', remaining_amount: '7,243'}],
    top_items: [
      {display_name: '小豆体验套餐', category: 1, used_amount: '0', total_amount: '7,200', used_percent: 0,
        end_time: 1798256400000, time_type: 2, user_id: 'synthetic-id'},
      {display_name: '活动赠送额度', category: 3, used_amount: '57', total_amount: '200', used_percent: 28.5,
        end_time: 1796874780000, time_type: 2}],
    has_more: true}}};
}
test('quota packages (free trial / gifts) project balance without identity', () => {
  const value = project(balanceFixture());
  assert.equal(value.status, 'connected');
  assert.equal(value.windows.length, 0);
  assert.equal(value.balance.total, 14443);
  assert.equal(JSON.stringify(value.balance.summaries), JSON.stringify([{category: 1, remaining: 7200}, {category: 3, remaining: 7243}]));
  assert.equal(value.balance.items[1].name, '活动赠送额度');
  assert.equal(value.balance.items[1].used, 57);
  assert.equal(value.balance.items[1].total, 200);
  assert.equal(value.balance.items[0].end_time_ms, 1798256400000);
  assert.equal(value.balance.has_more, true);
  assert.equal(JSON.stringify(value).includes('synthetic'), false);
});
test('package amounts accept 万 and reject junk instead of guessing zero', () => {
  const raw = balanceFixture();
  raw.data.quota_balance_overview.total_remaining_amount = '1.2万';
  raw.data.quota_balance_overview.top_items[0].used_amount = 'abc';
  raw.data.quota_balance_overview.top_items[0].used_percent = 'x';
  const value = project(raw);
  assert.equal(value.balance.total, 12000);
  assert.equal(value.balance.items[0].used, null);
  assert.equal(value.balance.items[0].used_percent, null);
  raw.data.quota_balance_overview = {total_remaining_amount: 'n/a', top_items: []};
  assert.equal(project(raw), null);
});
test('subscription windows and packages can coexist', () => {
  const raw = fixture();
  raw.data.quota_balance_overview = balanceFixture().data.quota_balance_overview;
  const value = project(raw);
  assert.equal(value.windows.length, 2);
  assert.equal(value.balance.total, 14443);
});
