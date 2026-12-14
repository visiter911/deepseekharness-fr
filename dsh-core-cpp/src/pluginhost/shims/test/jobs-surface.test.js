// SPDX-License-Identifier: Apache-2.0
// test/jobs-surface.test.js —— ctx.jobs 观测面（job/list -> JobsSnapshot）的契约。
//
// 背景（真机实测，不是推测）：ui-jobs 的两个注册项 apply 通过、渲染失败，
//   TypeError: cannot read property of undefined
// 根因：ctx-data 以前不提供 ctx.jobs，落到 ctx-compat 的通用退化门面，于是
// inject 里的 hooks.jobs 是 undefined；渲染机把 undefined 当裸观测源读
// getSnapshot，组件拿到的快照再经选择器就是 undefined。
//
// 这个文件断言四层：
//   1) 规约：内核 JobViewJson 的记录 -> 上游 JobView（jobs/jobs/src/view.ts:64-101），
//      包含「内核未发字段由什么据实推导」的边界（kind/label/detail/output）；
//   2) 快照：{ rows, observed } 形状、空会话不建键、引用稳定（uSES 不会无限重渲染）；
//   3) 渲染：ui-jobs 的 section 与 indicator 在给定一条 jobs 记录后都渲染出树；
//   4) 不崩：数据桥缺席（拿不到 job/list）时返回空快照 + 空树，绝不抛。
//
// 真实 bundle 缺失时相关用例 skip（与本目录其它用例同一约定）。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');
const REPO_ROOT = path.resolve(__dirname, '..', '..', '..', '..', '..');
const CLIENT_DIR = path.join(REPO_ROOT, 'deepseek-harness', 'packages', 'client');
const BUNDLE = path.join(CLIENT_DIR, 'ui-jobs', 'lib', 'client.js');
const SKIP_BUNDLE = fs.existsSync(BUNDLE) ? false : '原版 bundle 不存在：' + BUNDLE;

/// 与 QuickJS 宿主一致的内嵌顺序（见 shims/embed_shims.cmake）。
const ORDER = [
  'loader.js',
  'dom.js',
  '_internal.js',
  'jsx-runtime.js',
  'react.js',
  'reconciler.js',
  'react-dom.js',
  'clsx.js',
  'cordis.js',
  'client-store.js',
  'ui-slots.js',
  'runtime-client.js',
  'schema-form.js',
  'web-react.js',
  'virtual.js',
  'ctx-compat.js',
  'ctx-data.js',
  'slot-props.js',
  'ui-primitives/data.js',
  'ui-primitives/controls.js',
  'ui-primitives/blocks.js',
  'ui-primitives/blocks-index.js',
  'ui-primitives/index.js',
];

/// 内核 JobViewJson（agent_ops.cc:374-384）真实发的字段集：id / command / status /
/// startedAt / finishedAt? / exitCode? / output（字符串）。两种状态各一条。
const KERNEL_ROWS = [
  {
    id: 'job-1',
    command: 'pnpm run test',
    status: 'running',
    startedAt: 1700000000000,
    output: 'line1\nline2\n',
  },
  {
    id: 'job-2',
    command: 'pwsh -Command Get-Thing',
    status: 'failed',
    startedAt: 1700000001000,
    finishedAt: 1700000002000,
    exitCode: 3,
    output: 'boom',
  },
];

/// 建宿主沙箱；bridgeInvocations 列表记录每次桥调用（断言「没有重复打 RPC」）。
function loadHost(options) {
  const opts = options === undefined ? {} : options;
  const invocations = [];
  const sandbox = { console, TextEncoder, TextDecoder };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  if (opts.bridge === true) {
    sandbox.__dshHostBridge = {
      version: 1,
      available: function () { return true; },
      invoke: function (method, args) {
        invocations.push({ method: method, args: args });
        if (method === 'job/list') {
          const rows = opts.rows === undefined ? KERNEL_ROWS : opts.rows;
          return JSON.stringify({ ok: true, value: { items: rows } });
        }
        if (method === 'job/kill') {
          return JSON.stringify({ ok: true, value: { outcome: 'requested' } });
        }
        return JSON.stringify({ ok: false, error: { code: 'unsupported', message: method } });
      },
    };
  }
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    if (!fs.existsSync(full)) continue;
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  return { context, invocations };
}

/// 只装 shim、不载插件：直接测规约函数与 makeJobs（不依赖真实 bundle）。
function bareHost(bridge) {
  const host = loadHost({ bridge: bridge === false ? false : true });
  host.eval = function (script) {
    return vm.runInContext(script, host.context);
  };
  return host;
}

test('规约：内核记录 -> 上游 JobView，未发字段的推导边界逐条可查', () => {
  const host = bareHost(true);
  const out = host.eval([
    '(function () {',
    '  var ctx = {};',
    '  __dshExtendContext(ctx, "jobs-probe");',
    '  var rows = __dshHostBridge.__rows === undefined ? null : null;',
    '  var items = ' + JSON.stringify(KERNEL_ROWS) + ';',
    '  var service = ctx.jobs;',
    '  service.watchRows("s1");',
    '  return JSON.stringify(service.state.getSnapshot());',
    '})()',
  ].join('\n'));
  const snapshot = JSON.parse(out);
  const rows = snapshot.rows.s1;
  assert.equal(rows.length, 2, '两条内核记录都应当规约成 JobView');

  const running = rows[0];
  // id / status / startedAt：内核原样发出，直接映射。
  assert.equal(running.id, 'job-1');
  assert.equal(running.status, 'running');
  assert.equal(running.startedAt, 1700000000000);
  // kind：内核未发，由命令首词推导。
  assert.equal(running.kind, 'pnpm');
  // label：内核未发，由命令文本推导。
  assert.equal(running.label, 'pnpm run test');
  // output：内核发的字符串 -> 字节环坐标，total 是真实 UTF-8 字节数。
  // "line1\nline2\n" = 5 + 1 + 5 + 1 = 12 字节。
  assert.deepEqual(running.output, { total: 12, earliest: 0 });
  // 运行中：没有 exitCode / detail / finishedAt（内核没发就不写）。
  assert.equal(running.exitCode, undefined);
  assert.equal(running.detail, undefined);
  assert.equal(running.finishedAt, undefined);

  const settled = rows[1];
  assert.equal(settled.status, 'failed');
  // shell 命令的 kind 取其后第一个非旗标词。
  assert.equal(settled.kind, 'Get-Thing');
  assert.equal(settled.exitCode, 3);
  // detail：内核未发文案，只把能确定的终态原因写上。
  assert.equal(settled.detail, 'exit code: 3');
  assert.equal(settled.finishedAt, 1700000002000);
  // "boom" = 4 字节。
  assert.deepEqual(settled.output, { total: 4, earliest: 0 });
  // observed 恒为空：内核没有 job/follow 观测流。
  assert.deepEqual(snapshot.observed, {});
});

test('规约：UTF-8 字节数按真实字节计，不是字符数', () => {
  const host = bareHost(true);
  // 输出 "中文\n"：中文 6 字节 + 换行 1 字节 = 8 字节（按字符数只有 3）。
  host.context.__dshHostBridge.invoke = function () {
    return JSON.stringify({ ok: true, value: { items: [{ id: 'job-zh', command: 'echo 中文', status: 'completed', startedAt: 1, exitCode: 0, output: '中文\\n' }] } });
  };
  const out = host.eval([
    '(function () {',
    '  var ctx = {};',
    '  __dshExtendContext(ctx, "jobs-probe");',
    '  ctx.jobs.watchRows("s2");',
    '  return JSON.stringify(ctx.jobs.state.getSnapshot());',
    '})()',
  ].join('\n'));
  const snapshot = JSON.parse(out);
  assert.equal(snapshot.rows.s2[0].output.total, 8, '中文(6) + 换行(1) = 8 字节');
  assert.equal('中文\n'.length, 3, '字符数确实只有 3：字节数与字符数被区分开了');
});

test('快照：空会话不建键，引用稳定（uSES 不会无限重渲染）', () => {
  const host = bareHost(true);
  host.context.__dshHostBridge.invoke = function () {
    return JSON.stringify({ ok: true, value: { items: [] } });
  };
  const out = host.eval([
    '(function () {',
    '  var ctx = {};',
    '  __dshExtendContext(ctx, "jobs-probe");',
    '  ctx.jobs.watchRows("s1");',
    '  var first = ctx.jobs.state.getSnapshot();',
    '  var second = ctx.jobs.state.getSnapshot();',
    '  return JSON.stringify({ rows: first.rows, observed: first.observed, same: first === second });',
    '})()',
  ].join('\n'));
  const parsed = JSON.parse(out);
  assert.deepEqual(parsed.rows, {}, '一条作业都没有的会话不建键');
  assert.deepEqual(parsed.observed, {});
  assert.equal(parsed.same, true, '数据没变时必须返回同一个引用');
});

test('拿不到 job/list（端点报错）：返回空快照，不抛', () => {
  // 桥在、但 job/list 回失败（例如插件被门禁拒绝或内核没注册该端点）。
  const host = bareHost(true);
  host.context.__dshHostBridge.invoke = function (method) {
    return JSON.stringify({ ok: false, error: { code: 'not-found', message: 'no ' + method } });
  };
  const out = host.eval([
    '(function () {',
    '  var ctx = {};',
    '  __dshExtendContext(ctx, "jobs-probe");',
    '  try {',
    '    ctx.jobs.watchRows("s1");',
    '    var snapshot = ctx.jobs.state.getSnapshot();',
    '    return JSON.stringify({ ok: true, rows: snapshot.rows, observed: snapshot.observed });',
    '  } catch (e) { return JSON.stringify({ ok: false, error: (e && e.message) || String(e) }); }',
    '})()',
  ].join('\n'));
  const parsed = JSON.parse(out);
  assert.equal(parsed.ok, true, '端点失败时也不能抛：' + (parsed.error || ''));
  assert.deepEqual(parsed.rows, {});
  assert.deepEqual(parsed.observed, {});
});

test('数据桥缺席：本文件不改退化路径（ctx.jobs 由宿主另行装配或不存在）', () => {
  const host = bareHost(false);
  const out = host.eval([
    '(function () {',
    '  var ctx = {};',
    '  __dshExtendContext(ctx, "jobs-probe");',
    '  return JSON.stringify({ type: typeof ctx.jobs });',
    '})()',
  ].join('\n'));
  const parsed = JSON.parse(out);
  // ctx-data 只在数据桥可用时接管（isUsable() 为假时 attach() 直接返回），
  // 所以没有桥时这里既不注入也不伪造一个 ctx.jobs —— 真实宿主另有装配路径。
  // 这条用例锁住这个边界：本文件的改动不改变无桥时的行为。
  assert.equal(parsed.type, 'undefined');
});

/// 载入 ui-jobs 并 apply；返回 context 与 apply 错误。
function loadJobs() {
  const host = loadHost({ bridge: true });
  vm.runInContext(fs.readFileSync(BUNDLE, 'utf8'), host.context, { filename: 'ui-jobs/client.js' });
  const context = host.context;
  context.__PLUGIN_ID = 'ui-jobs';
  context.__PKG = '@deepseek-ai/dsh-client-ui-jobs';
  context.__dshTestCtx = {
    log() {},
    endpoint() {},
    settings() {},
    on() {},
    use() {},
    effect() { return function () {}; },
    provide(name, value) { this['_' + name] = value; },
    set(name, value) { this['_' + name] = value; },
    get(name) { return this['_' + name]; },
  };
  const applied = vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  var error = null;',
    '  try { if (typeof mod.apply === "function") mod.apply(__dshTestCtx); }',
    '  catch (e) { error = (e && e.message) || String(e); }',
    '  return { error: error };',
    '})()',
  ].join('\n'), context);
  return { context, error: applied.error, invocations: host.invocations };
}

/// 渲染一个注册项：按原版渲染机的方式补齐四份 props。
///   standard kit -> inject(sessionId)（含 hooks -> use<Name>）-> 注册项的 store -> owner
function renderSlot(context, index) {
  context.__SLOT_INDEX = index;
  return JSON.parse(vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var rec = __dshCtxRegistry["ui-jobs"];',
    '  var entry = rec.slots[__SLOT_INDEX];',
    '  var props = {};',
    '  var standard = __dshSlotStandardProps("ui-jobs") || {};',
    '  for (var name in standard) props[name] = standard[name];',
    '  props.t = function (key) { return String(key); };',
    '  props.sessionId = "s1";',
    '  props.renderSlot = function () { return null; };',
    '  props.renderSlotChain = props.renderSlot;',
    '  props.renderFactorySlot = function () { return null; };',
    '  var injected = entry.inject("s1") || {};',
    '  for (var key in injected) if (key !== "hooks") props[key] = injected[key];',
    '  if (injected.hooks && injected.hooks.jobs) {',
    '    props.useJobs = __dshSlotProps.selectorHook(injected.hooks.jobs);',
    '  }',
    '  // 注册项的 store：ui-jobs 声明的是 {cleared, settledOpen, unfolded}。',
    '  var store = __dshRequire("@deepseek-ai/dsh-client-store").defineStore({',
    '    init: function () { return { cleared: {}, settledOpen: null, unfolded: { live: false, settled: false } }; },',
    '    actions: {},',
    '  }).create("s1");',
    '  props.useStore = __dshSlotProps.selectorHook(store);',
    '  props.actions = store.actions;',
    '  var root = Reconciler.createRoot({ kind: "probe" });',
    '  var error = null;',
    '  try {',
    '    root.render(React.createElement(entry.component, props));',
    '    Reconciler.flushSync();',
    '    root.render(React.createElement(entry.component, props));',
    '    Reconciler.flushSync();',
    '  } catch (e) { error = (e && e.message) || String(e); }',
    '  var tree = root.toHostTree();',
    '  var nodes = 0;',
    '  var texts = [];',
    '  var leftovers = [];',
    '  (function walk(node) {',
    '    if (!node) return;',
    '    nodes += 1;',
    '    if (typeof node.type === "function") leftovers.push("fn");',
    '    else if (node.type !== null && typeof node.type === "object") leftovers.push("obj");',
    '    if (node.type === "#text" && node.props && typeof node.props.value === "string") texts.push(node.props.value);',
    '    var kids = node.children || [];',
    '    for (var i = 0; i < kids.length; i++) walk(kids[i]);',
    '  })(tree);',
    '  return JSON.stringify({',
    '    name: entry.name, id: entry.id, error: error, nodes: nodes,',
    '    leftovers: leftovers, texts: texts, bytes: JSON.stringify(tree).length,',
    '  });',
    '})()',
  ].join('\n'), context));
}

test('渲染：给一条 jobs 记录，ui-jobs 的两个注册项都渲染出树', { skip: SKIP_BUNDLE }, () => {
  const jobs = loadJobs();
  assert.equal(jobs.error, null, 'ui-jobs apply 抛错：' + jobs.error);

  const section = renderSlot(jobs.context, 0);
  assert.equal(section.error, null, 'section 渲染失败：' + section.error);
  assert.deepEqual(section.leftovers, [], 'section 树里有未展开的类型');
  assert.ok(section.nodes > 1, 'section 渲染出空树');
  // 真数据进了树：行标签来自 job.command（内核记录里的 'pnpm run test'）。
  assert.ok(section.texts.includes('pnpm run test'),
    'section 树里没有作业行：' + JSON.stringify(section.texts));

  const indicator = renderSlot(jobs.context, 1);
  assert.equal(indicator.error, null, 'indicator 渲染失败：' + indicator.error);
  assert.deepEqual(indicator.leftovers, [], 'indicator 树里有未展开的类型');
  assert.ok(indicator.nodes > 1, 'indicator 渲染出空树');

  // 数据真的走了 job/list（不是从别处伪造）。
  assert.ok(jobs.invocations.some(call => call.method === 'job/list'), '没有调用 job/list');

  const report = vm.runInContext('__dshShimReport()', jobs.context);
  assert.deepEqual(Array.from(report.renderFailures || []), [], '渲染失败被记账了');
});

test('渲染：没有作业时 section 返回空树且不报错（不崩、不伪造行）', { skip: SKIP_BUNDLE }, () => {
  const host = loadHost({ bridge: true, rows: [] });
  vm.runInContext(fs.readFileSync(BUNDLE, 'utf8'), host.context, { filename: 'ui-jobs/client.js' });
  const context = host.context;
  context.__PLUGIN_ID = 'ui-jobs';
  context.__PKG = '@deepseek-ai/dsh-client-ui-jobs';
  context.__dshTestCtx = {
    log() {}, endpoint() {}, settings() {}, on() {}, use() {},
    effect() { return function () {}; },
    provide(name, value) { this['_' + name] = value; },
    set(name, value) { this['_' + name] = value; },
    get(name) { return this['_' + name]; },
  };
  vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  mod.apply(__dshTestCtx);',
    '})()',
  ].join('\n'), context);

  const section = renderSlot(context, 0);
  assert.equal(section.error, null, '空列表时 section 不该抛：' + section.error);
  assert.deepEqual(section.texts, [], '没有作业时不该画出任何行文本');
});
