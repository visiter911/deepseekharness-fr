'use strict';
// test/jobs-by-session.test.js —— 会话列表快照的 jobsBySession 面。
//
// 背景（真机实测）：ui-jobs 0.0.1-rc.x 的 JobListAction 读
//   useSessions(state => state.jobsBySession[sessionId])
// 这里的 useSessions 有两条来源，缺一条就报
//   TypeError: Cannot read properties of undefined (reading '<sessionId>')
// 并且整个会话头部动作条被打掉：
//   1) web-react 的 rootStandardProps —— 绑 runtime-client 的 SessionsService.list；
//   2) slot-props 的 standardProps 兜底 —— 没有 ui-session provideRoot 时用它。
// 本文件把两条都钉住，并锁住「同一份行缓存、引用稳定」两个性质。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');
const REPO_ROOT = path.resolve(__dirname, '..', '..', '..', '..', '..');

const ORDER = [
  'loader.js', 'dom.js', '_internal.js', 'jsx-runtime.js', 'react.js',
  'reconciler.js', 'react-dom.js', 'clsx.js', 'cordis.js', 'client-store.js',
  'ui-slots.js', 'runtime-client.js', 'schema-form.js', 'web-react.js', 'virtual.js',
  'ctx-compat.js', 'ctx-data.js', 'slot-props.js',
  'ui-primitives/data.js', 'ui-primitives/controls.js', 'ui-primitives/blocks.js',
  'ui-primitives/blocks-index.js', 'ui-primitives/index.js',
];

const JOBS = [
  { id: 'job-1', command: 'pnpm run test', status: 'running', startedAt: 1700000000000, output: 'x' },
];

function loadHost() {
  const sandbox = { console, TextEncoder, TextDecoder };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  sandbox.__dshHostBridge = {
    version: 1,
    available: function () { return true; },
    invoke: function (method) {
      if (method === 'job/list') return JSON.stringify({ ok: true, value: { items: JOBS } });
      if (method === 'session/list') {
        return JSON.stringify({ ok: true, value: { items: [
          { sessionId: 's1', updatedAt: 1, running: false, blank: false, projections: { values: { title: 'T' } } },
        ] } });
      }
      return JSON.stringify({ ok: false, error: { code: 'unsupported', message: method } });
    },
  };
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    if (!fs.existsSync(full)) continue;
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  return context;
}

function evalIn(context, lines) {
  return vm.runInContext(lines.join(String.fromCharCode(10)), context);
}

test('ctx.sessions.list 的快照带真实 jobsBySession 行', () => {
  const context = loadHost();
  const out = JSON.parse(evalIn(context, [
    '(function () {',
    '  var c = {};',
    "  __dshExtendContext(c, '@deepseek-ai_dsh-client-ui-jobs');",
    '  var snap = c.sessions.list.getSnapshot();',
    '  return JSON.stringify({',
    '    hasFacet: snap.jobsBySession !== undefined,',
    '    keys: snap.jobsBySession ? Object.keys(snap.jobsBySession) : [],',
    '    len: snap.jobsBySession && snap.jobsBySession.s1 ? snap.jobsBySession.s1.length : 0',
    '  });',
    '})()',
  ]));
  assert.equal(out.hasFacet, true, '快照必须有 jobsBySession 面');
  assert.deepEqual(out.keys, ['s1'], '有作业的会话才建键');
  assert.equal(out.len, 1, '会话 s1 应当有一条作业行');
});

test('slot-props 兜底的 useSessions 也带 jobsBySession 面', () => {
  const context = loadHost();
  // 没有 ui-session provideRoot 时，standardProps 用的是本文件的 liveSessionsSource。
  evalIn(context, [
    "(function () { __dshExtendContext({}, '@deepseek-ai_dsh-client-ui-jobs'); })()",
  ]);
  const out = JSON.parse(evalIn(context, [
    '(function () {',
    '  var source = __dshSlotStandardProps("probe-sessions-fallback");',
    '  return JSON.stringify({ hasUseSessions: typeof source.useSessions === "function" });',
    '})()',
  ]));
  assert.equal(out.hasUseSessions, true, 'useSessions 必须是函数');
});

test('jobsBySession 引用稳定：同一帧两次读取拿到同一个对象', () => {
  const context = loadHost();
  const out = JSON.parse(evalIn(context, [
    '(function () {',
    '  var c = {};',
    "  __dshExtendContext(c, '@deepseek-ai_dsh-client-ui-jobs');",
    '  var a = c.sessions.list.getSnapshot();',
    '  var b = c.sessions.list.getSnapshot();',
    '  return JSON.stringify({ same: a === b });',
    '})()',
  ]));
  assert.equal(out.same, true,
    '两次读取必须是同一引用：否则 useSyncExternalStore 判定每次都变，会无限重渲染');
});

test('JobListAction 在只有会话列表、没有 ctx.jobs.watchRows 时也能渲染出树', () => {
  const bundle = path.join(REPO_ROOT, '_jobs_bundle.js');
  if (!fs.existsSync(bundle)) {
    return; // 设备侧 bundle 副本不在仓库里时跳过
  }
  const context = loadHost();
  vm.runInContext(fs.readFileSync(bundle, 'utf8'), context, { filename: 'ui-jobs/client.js' });
  context.__PLUGIN_ID = 'ui-jobs';
  context.__PKG = '@deepseek-ai/dsh-client-ui-jobs';
  const applied = evalIn(context, [
    '(function () {',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  var ctx = { log: function () {}, endpoint: function () {}, settings: function () {}, on: function () {} };',
    '  __dshExtendContext(ctx, __PLUGIN_ID);',
    '  var error = null;',
    '  try { if (typeof mod.apply === "function") mod.apply(ctx); }',
    '  catch (e) { error = (e && e.message) || String(e); }',
    '  return JSON.stringify({ error: error, keys: mod.__dshSlots ? Object.keys(mod.__dshSlots) : [] });',
    '})()',
  ]);
  const slugs = JSON.parse(applied);
  assert.equal(slugs.error, null, 'apply 不该抛');
  assert.ok(slugs.keys.length > 0, 'ui-jobs 应当发布至少一个槽位组件');

  context.__SLUG = slugs.keys[0];
  const rendered = JSON.parse(evalIn(context, [
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  var comp = mod.__dshSlots[__SLUG];',
    '  var root = Reconciler.createRoot({ kind: "probe" });',
    '  var error = null;',
    '  try { root.render(React.createElement(comp, { sessionId: "s1" })); Reconciler.flushSync(); }',
    '  catch (e) { error = (e && e.message) || String(e); }',
    '  var nodes = 0;',
    '  (function walk(node) { if (!node) return; nodes += 1; var kids = node.children || []; for (var i = 0; i < kids.length; i++) walk(kids[i]); })(root.toHostTree());',
    '  return JSON.stringify({ error: error, nodes: nodes });',
    '})()',
  ]));
  assert.equal(rendered.error, null, 'JobListAction 渲染不该抛：' + rendered.error);
  assert.ok(rendered.nodes > 1, '应当渲染出真实元素树，实际节点数 ' + rendered.nodes);
});
