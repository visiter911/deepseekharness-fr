// SPDX-License-Identifier: Apache-2.0
// test/render-real-plugins.test.js —— 用**真实原版插件 bundle**跑「渲染」而不只是 apply。
//
// 覆盖的缺口（每一条都是实测撞出来的，不是推测）：
//   * React.Children.map 对 null / 条件渲染 → 原版多数组件靠它拼列表；
//   * React.cloneElement 合并 props 的顺序（config 覆盖、children 末位实参覆盖）；
//   * useSyncExternalStore（client/store 的观测源都走它，订阅身份必须稳定）；
//   * React.lazy / Suspense（同步 factory 与 thenable 两条路径）；
//   * forwardRef 的 ref 指向宿主节点；
//   * React.memo 的自定义 compare（相等时连 hooks 都不跑）；
//   * 错误边界（getDerivedStateFromError）：一条 slot 崩掉不能带崩整棵树；
//   * hooks 顺序稳定性（同一 fiber 多次渲染槽位不变）。
//
// 另外覆盖「apply 通过但渲染失败」的三类真实原因：
//   1) ctx 门面缺成员（locale.subscribe / slots.entriesOfSlot / layout.toggleSidebar…）；
//   2) 槽位注册项丢字段（options / inject）—— 宿主拿不到 inject(sessionId)；
//   3) 插件的 inject 工厂与站席 hook 缺失（useRemoteAccess / useProjection…）。
//
// 断言口径：三个真实插件 apply 不抛、每个注册项都能渲染出宿主树、树里没有
// 函数/对象类型的残留（那说明协调器没展开组件）、renderFailures 为空。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');
const CLIENT_DIR = path.join(__dirname, '..', '..', '..', '..', '..', 'deepseek-harness', 'packages', 'client');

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

/// 三个真实原版插件：ui-goal（会话节点 + 输入坞）、ui-sidebar（全局槽位）、
/// ui-commands（输入浮层）。选它们是因为分别踩到不同缺口。
const PLUGINS = [
  { id: 'ui-goal', pkg: '@deepseek-ai/dsh-client-ui-goal' },
  { id: 'ui-sidebar', pkg: '@deepseek-ai/dsh-client-ui-sidebar' },
  { id: 'ui-commands', pkg: '@deepseek-ai/dsh-client-ui-commands' },
];

function bundlePath(id) {
  return path.join(CLIENT_DIR, id, 'lib', 'client.js');
}

function missingBundle(id) {
  const file = bundlePath(id);
  return fs.existsSync(file) ? false : '原版 bundle 不存在：' + file;
}

/// 建一个干净的宿主沙箱并按内嵌顺序求值全部 shim（等价于 QuickJS 的一个 context）。
function loadHost() {
  const sandbox = { console };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    assert.ok(fs.existsSync(full), '缺少 shim：' + file);
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  return context;
}

/// 载入并 apply 一个真实 bundle；返回 { context, ctx, registry }。
function applyReal(id) {
  const context = loadHost();
  vm.runInContext(fs.readFileSync(bundlePath(id), 'utf8'), context, { filename: id + '/client.js' });
  context.__PLUGIN_ID = id;
  const ctx = { log() {}, endpoint() {}, settings() {}, on() {} };
  context.__dshTestCtx = ctx;
  const result = vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin(' + JSON.stringify('@deepseek-ai/dsh-client-' + id) + ');',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  var error = null;',
    '  try { mod.apply(__dshTestCtx); } catch (e) { error = (e && e.message) || String(e); }',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  return { error: error, keys: Object.keys(mod), slots: ((rec && rec.slots) || []).length };',
    '})()',
  ].join('\n'), context);
  return { context, ctx, result };
}

/// 渲染一个槽位注册项：按原版渲染机的方式补齐四份 props。
///   standard kit（provideRoot 汇总 + 兜底）→ inject(sessionId) → owner props。
function renderSlot(context, index, extra) {
  context.__SLOT_INDEX = index;
  context.__EXTRA = extra || {};
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  var entry = rec.slots[__SLOT_INDEX];',
    '  var props = {};',
    '  var standard = __dshSlotStandardProps(__PLUGIN_ID) || {};',
    '  for (var name in standard) props[name] = standard[name];',
    '  props.t = function (key) { return String(key); };',
    '  props.renderSlot = function (slot) { return React.createElement("i", { "data-slot": slot }); };',
    '  props.renderSlotChain = props.renderSlot;',
    '  props.renderFactorySlot = function (name) { return React.createElement("i", { "data-factory": name }); };',
    '  props.sessionId = "s1";',
    '  if (typeof entry.inject === "function") {',
    '    var injected = entry.inject("s1") || {};',
    '    for (var key in injected) if (key !== "hooks") props[key] = injected[key];',
    '    var hooks = injected.hooks;',
    '    if (hooks) for (var hookName in hooks) {',
    '      props["use" + hookName.charAt(0).toUpperCase() + hookName.slice(1)] =',
    '        __dshSlotProps.selectorHook(hooks[hookName]);',
    '    }',
    '  }',
    '  for (var extraName in __EXTRA) props[extraName] = __EXTRA[extraName];',
    '  var root = Reconciler.createRoot({ kind: "test" });',
    '  var error = null;',
    '  try {',
    '    root.render(React.createElement(entry.component, props));',
    '    Reconciler.flushSync();',
    '  } catch (e) { error = (e && e.message) || String(e); }',
    '  var tree = root.toHostTree();',
    '  var nodes = 0;',
    '  var leftovers = [];',
    '  var texts = [];',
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
    '    name: entry.name, key: entry.key, id: entry.id,',
    '    error: error, nodes: nodes, leftovers: leftovers, texts: texts,',
    '    tree: tree,',
    '  });',
    '})()',
  ].join('\n'), context);
  return JSON.parse(json);
}

/// 会话节点的 owner props：conversation 渲染机给节点视图的 `node`（kind/data 等）。
function sampleNode() {
  return {
    key: 'n1', kind: 'sample', id: 'n1', target: 'chat', anchorSeq: 1,
    visibility: 'visible', location: { kind: 'unresolved' },
    data: { commandId: 1, text: 'hello', time: 0, name: 'goal', args: '' },
  };
}

function ownerPropsFor(name) {
  if (name === 'conversation.user.text.node' || name === 'conversation.chat.node') {
    return { node: sampleNode(), raw: '/goal hello' };
  }
  if (name === 'sidebar' || name === 'shell.leading') return { collapsed: false, width: 300, drawer: false };
  return {};
}

for (const plugin of PLUGINS) {
  const skip = missingBundle(plugin.id);

  test('真实插件 ' + plugin.id + '：apply 与实际渲染都成功', { skip }, () => {
    const { context, result } = applyReal(plugin.id);
    assert.equal(result.error, null, plugin.id + ' apply 抛错：' + result.error);
    assert.ok(result.slots > 0, plugin.id + ' 没有注册任何槽位');

    // 逐个注册项渲染：每一个都必须产出宿主树，且树里没有未展开的组件。
    const failures = [];
    const rendered = [];
    for (let i = 0; i < result.slots; i += 1) {
      const name = vm.runInContext('__dshCtxRegistry[__PLUGIN_ID].slots[' + i + '].name', context);
      const out = renderSlot(context, i, ownerPropsFor(name));
      assert.equal(out.leftovers.length, 0,
        plugin.id + ' 的槽位 ' + out.name + ' 渲染残留未展开类型：' + out.leftovers.join(','));
      if (out.error !== null) {
        failures.push(out.name + ' -> ' + out.error);
        continue;
      }
      assert.ok(out.nodes > 0, plugin.id + ' 的槽位 ' + out.name + ' 渲染出空树');
      rendered.push(out);
    }
    assert.deepEqual(failures, [], plugin.id + ' 有槽位渲染失败：\n' + failures.join('\n'));
    assert.ok(rendered.length > 0, plugin.id + ' 没有任何成功渲染的槽位');

    // 渲染期失败必须被 report() 记账（诊断端点读的就是这个字段）。
    const report = vm.runInContext('__dshShimReport()', context);
    assert.deepEqual(Array.from(report.renderFailures), [],
      plugin.id + ' 记录了渲染失败：' + JSON.stringify(Array.from(report.renderFailures)));
  });
}

test('渲染失败会进 __dshShimReport().renderFailures（带插件 id 与错误首行）', () => {
  const context = loadHost();
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  function Broken() { throw new Error("boom\\nstack line"); }',
    '  var mod = { apply: function () {} };',
    '  var root = Reconciler.createRoot({});',
    '  var error = null;',
    '  try { root.render(React.createElement(Broken)); Reconciler.flushSync(); }',
    '  catch (e) { error = e.message; }',
    '  var report = __dshShimReport();',
    '  return JSON.stringify({ error: error, failures: report.renderFailures, count: report.renderFailureCount });',
    '})()',
  ].join('\n'), context);
  const out = JSON.parse(json);
  assert.equal(out.error, 'boom\nstack line');
  assert.equal(out.count, 1);
  assert.equal(out.failures[0].message, 'boom');
  assert.equal(typeof out.failures[0].pluginId, 'string');
  assert.equal(out.failures[0].count, 1);
});

test('错误边界接住子树崩溃：兄弟槽位照常渲染', () => {
  const context = loadHost();
  const tree = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  function Boundary(props) { React.Component.call(this, props); this.state = { failed: false }; }',
    '  Boundary.prototype = Object.create(React.Component.prototype);',
    '  Boundary.getDerivedStateFromError = function () { return { failed: true }; };',
    '  Boundary.prototype.render = function () {',
    '    return this.state.failed',
    '      ? React.createElement("span", { \'data-slot-error\': \'crash\' })',
    '      : this.props.children;',
    '  };',
    '  function Boom() { throw new Error("render boom"); }',
    '  function Fine() { return React.createElement("b", null, "fine"); }',
    '  var root = Reconciler.createRoot({});',
    '  root.render(React.createElement("div", null,',
    '    React.createElement(Boundary, null, React.createElement(Boom)),',
    '    React.createElement(Fine)));',
    '  Reconciler.flushSync();',
    '  return JSON.stringify(root.toHostTree());',
    '})()',
  ].join('\n'), context);
  const host = JSON.parse(tree);
  assert.equal(host.type, 'div');
  assert.equal(host.children.length, 2);
  assert.equal(host.children[0].type, 'span');
  assert.equal(host.children[0].props['data-slot-error'], 'crash');
  assert.equal(host.children[1].type, 'b');
});

test('React 语义对照：Children.map / cloneElement / memo compare / forwardRef / lazy / uSES', () => {
  const context = loadHost();
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var out = {};',
    '  out.childrenMapNull = React.Children.map(null, function (c) { return c; });',
    '  out.childrenCountMixed = React.Children.count([null, "a", false, React.createElement("b")]);',
    '  var base = React.createElement("div", { a: 1, b: 2, children: "kid" });',
    '  var cloned = React.cloneElement(base, { b: 3, c: 4 });',
    '  out.clone = [cloned.props.a, cloned.props.b, cloned.props.c, cloned.props.children];',
    '  var withKids = React.cloneElement(base, { b: 3 }, "x", "y");',
    '  out.cloneKids = withKids.props.children;',
    '  var calls = [];',
    '  var Memo = React.memo(function Inner(p) { calls.push(p.v); return React.createElement("i", null, String(p.v)); }, function (a, b) { return a.v === b.v; });',
    '  var root = Reconciler.createRoot({});',
    '  root.render(React.createElement(Memo, { v: 1 }));',
    '  Reconciler.flushSync();',
    '  root.render(React.createElement(Memo, { v: 1 }));',
    '  Reconciler.flushSync();',
    '  root.render(React.createElement(Memo, { v: 2 }));',
    '  Reconciler.flushSync();',
    '  out.memoCalls = calls;',
    '  var Forward = React.forwardRef(function (props, ref) {',
    '    return React.createElement("input", { ref: ref, value: props.value });',
    '  });',
    '  var ref = React.createRef();',
    '  var froot = Reconciler.createRoot({});',
    '  froot.render(React.createElement(Forward, { value: "q", ref: ref }));',
    '  Reconciler.flushSync();',
    '  out.forwardRefType = ref.current === null ? null : ref.current.type;',
    '  var Lazy = React.lazy(function () {',
    '    return { default: function LazyBody() { return React.createElement("em", null, "lazy"); } };',
    '  });',
    '  var lroot = Reconciler.createRoot({});',
    '  lroot.render(React.createElement(React.Suspense, { fallback: null }, React.createElement(Lazy)));',
    '  Reconciler.flushSync();',
    '  lroot.render(React.createElement(React.Suspense, { fallback: null }, React.createElement(Lazy)));',
    '  Reconciler.flushSync();',
    '  out.lazyType = lroot.toHostTree().type;',
    '  var listeners = [];',
    '  var value = 1;',
    '  var source = {',
    '    subscribe: function (fn) { listeners.push(fn); return function () {}; },',
    '    getSnapshot: function () { return value; },',
    '  };',
    '  var seen = [];',
    '  function Subscriber() {',
    '    var current = React.useSyncExternalStore(source.subscribe, source.getSnapshot, source.getSnapshot);',
    '    seen.push(current);',
    '    return React.createElement("u", null, String(current));',
    '  }',
    '  var sroot = Reconciler.createRoot({});',
    '  sroot.render(React.createElement(Subscriber));',
    '  Reconciler.flushSync();',
    '  value = 2;',
    '  for (var i = 0; i < listeners.length; i++) listeners[i]();',
    '  Reconciler.flushSync();',
    '  out.usesSeen = seen;',
    '  out.failures = __dshShimReport().renderFailures;',
    '  return JSON.stringify(out);',
    '})()',
  ].join('\n'), context);
  const out = JSON.parse(json);
  assert.equal(out.childrenMapNull, null);
  assert.equal(out.childrenCountMixed, 2);
  assert.deepEqual(out.clone, [1, 3, 4, 'kid']);
  assert.deepEqual(out.cloneKids, ['x', 'y']);
  assert.deepEqual(out.memoCalls, [1, 2], 'memo 自定义 compare 相等时必须跳过重渲染');
  assert.equal(out.forwardRefType, 'input', 'forwardRef 的 ref 要指向它渲染出的宿主节点');
  assert.equal(out.lazyType, 'em', 'lazy 同步 factory 应直接解析');
  assert.deepEqual(out.usesSeen, [1, 2], 'uSES 订阅变化后必须重绘');
  assert.deepEqual(out.failures, []);
});
