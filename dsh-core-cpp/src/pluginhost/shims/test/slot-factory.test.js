// SPDX-License-Identifier: Apache-2.0
// test/slot-factory.test.js —— registerFactory 必须走**被包装的**注册路径。
//
// 缺口（x2 实测撞出来的）：ctx-compat.js 的 registerFactory 以前是
// `return makeSlots(id).register(spec, Component)` —— 新建一个门面再登记，
// 于是 ctx-data.js 对 ctx.slots.register 的包装被绕开：
//   * 工厂定义从不发布 `__dshSlots.<slug>` 包装组件；
//   * plugin/slots 里也没有它的 componentPath。
// 修好以后，两条注册路径的**登记语义必须完全一致**：
//   * `__dshSlotSpecs` 的条目数、顺序、slug 不变（宿主/探针按它编号）；
//   * 多出来的只是配置面（factory/published/componentPath），不改既有字段。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');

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

/// 一个合成插件 bundle：同时用 register 与 registerFactory 注册，覆盖
/// 「有 inject / 无 inject / keyed slot 的 key 与 id 重名」三种形状。
const FIXTURE = [
  '(function () {',
  '  var React = __dshRequire("react");',
  '  function SlotBox(props) { return React.createElement("div", { "data-slot-box": props.t ? props.t("box") : "box" }); }',
  '  __ModuleLoader__.load({ id: "@fixture/factory-slots", factory: function (require) {',
  '    return {',
  '      apply: function (ctx) {',
  '        ctx.slots.register({ name: "probe.plain", order: 1 }, SlotBox);',
  '        ctx.slots.registerFactory({ name: "probe.plain.factory", scope: "root", locale: "probe" }, SlotBox);',
  '        ctx.slots.registerFactory({',
  '          name: "probe.keyed", key: "user", scope: "session",',
  '          inject: function () { return { label: "injected" }; },',
  '        }, SlotBox);',
  '        ctx.slots.register({ name: "probe.keyed", key: "user", id: "user-id" }, SlotBox);',
  '      },',
  '    };',
  '  } });',
  '})();',
].join('\n');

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
  // 数据桥：ctx-data 的 attach 只在桥可用时才接管 slots.register。
  vm.runInContext(
    'globalThis.__dshHostBridge = { version: 1, available: function () { return true; },'
    + ' invoke: function () { return JSON.stringify({ ok: false, error: { code: "stub", message: "stub" } }); } };',
    context);
  vm.runInContext(FIXTURE, context, { filename: 'factory-slots.client.js' });
  return context;
}

function applyFixture(context) {
  context.__PLUGIN_ID = 'factory-slots';
  context.__dshTestCtx = { log() {}, endpoint() {}, settings() {}, on() {} };
  return vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin("@fixture/factory-slots");',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  mod.apply(__dshTestCtx);',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  var exports = __dshPlugins["@fixture/factory-slots"];',
    '  return JSON.stringify({',
    '    slots: rec.slots.map(function (s) {',
    '      return { name: s.name, key: s.key, id: s.id, order: s.order, factory: s.factory,',
    '        componentPath: s.componentPath, published: s.published, hasComponent: s.hasComponent };',
    '    }),',
    '    specs: ((typeof __dshSlotSpecs === "undefined" ? null : __dshSlotSpecs[__PLUGIN_ID]) || []).map(function (s) {',
    '      return { name: s.name, key: s.key, id: s.id, componentPath: s.componentPath, factory: s.factory, published: s.published };',
    '    }),',
    '    publishedKeys: Object.keys(exports.__dshSlots || {}),',
    '    plainKind: typeof __dshComponent(__PLUGIN_ID, "__dshSlots.probe_plain"),',
    '    factoryKind: typeof __dshComponent(__PLUGIN_ID, "__dshSlots.probe_plain_factory"),',
    '    keyedKind: typeof __dshComponent(__PLUGIN_ID, "__dshSlots.user"),',
    '    idKind: typeof __dshComponent(__PLUGIN_ID, "__dshSlots.user_id"),',
    '  });',
    '})()',
  ].join('\n'), context);
}

test('registerFactory 经过被包装的 register：工厂定义也发布 __dshSlots.<slug>', () => {
  const context = loadHost();
  const out = JSON.parse(applyFixture(context));

  // 两条路径都发布组件（以前工厂定义那一条 published=false、没有任何键）。
  assert.deepEqual(out.publishedKeys.sort(), ['probe_plain', 'probe_plain_factory', 'user', 'user_id'].sort());
  assert.equal(out.factoryKind, 'function', '工厂定义应解析出包装组件');
  assert.equal(out.keyedKind, 'function', 'keyed slot 的 key 应解析出包装组件');
  assert.equal(out.idKind, 'function', '带 id 的注册项应解析出包装组件');
  assert.equal(out.plainKind, 'function', '普通注册项仍然发布');

  // componentPath / factory / published 三个字段与实际发布一致。
  for (const slot of out.slots) {
    assert.equal(typeof slot.componentPath, 'string', '每条登记项都要有 componentPath');
    assert.match(slot.componentPath, /^__dshSlots\.[A-Za-z0-9_]+$/);
    assert.equal(slot.published, true, slot.name + ' 应标记为已发布');
  }
  assert.deepEqual(out.slots.map((s) => s.factory), [false, true, true, false]);
});

test('__dshSlotSpecs 的编号与语义不变：顺序即注册顺序，slug 规则不变', () => {
  const context = loadHost();
  const out = JSON.parse(applyFixture(context));

  // 条目数与顺序：与「register / registerFactory 各算一次调用」完全一致。
  // slug 规则：id 优先，其次 key，最后 name；非 [A-Za-z0-9_] 换成下划线。
  assert.deepEqual(out.specs, [
    { name: 'probe.plain', componentPath: '__dshSlots.probe_plain', factory: false, published: true },
    { name: 'probe.plain.factory', componentPath: '__dshSlots.probe_plain_factory', factory: true, published: true },
    { name: 'probe.keyed', key: 'user', componentPath: '__dshSlots.user', factory: true, published: true },
    { name: 'probe.keyed', key: 'user', id: 'user-id', componentPath: '__dshSlots.user_id', factory: false, published: true },
  ].map((s) => JSON.parse(JSON.stringify(s))));
});

test('registerFactory 的返回值与 register 一致：都是 disposer', () => {
  const context = loadHost();
  const kinds = vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin("@fixture/factory-slots");',
    '  __dshTestCtx = { log: function () {}, endpoint: function () {}, settings: function () {}, on: function () {} };',
    '  __dshExtendContext(__dshTestCtx, "factory-slots");',
    '  var sl = __dshTestCtx.slots;',
    '  var a = sl.register({ name: "probe.a" }, function A() { return null; });',
    '  var b = sl.registerFactory({ name: "probe.b" }, function B() { return null; });',
    '  var before = __dshCtxRegistry["factory-slots"].slots.length;',
    '  if (typeof b === "function") b();',
    '  var afterFactory = __dshCtxRegistry["factory-slots"].slots.length;',
    '  if (typeof a === "function") a();',
    '  var afterPlain = __dshCtxRegistry["factory-slots"].slots.length;',
    '  return JSON.stringify({',
    '    a: typeof a, b: typeof b,',
    '    before: before, afterFactory: afterFactory, afterPlain: afterPlain,',
    '  });',
    '})()',
  ].join('\n'), context);
  const out = JSON.parse(kinds);
  assert.equal(out.a, 'function');
  assert.equal(out.b, 'function');
  assert.equal(out.afterFactory, out.before - 1, '工厂定义的 disposer 必须真的删掉登记项');
  assert.equal(out.afterPlain, out.afterFactory - 1);
});

test('没有数据桥时组件不发布：published=false，但 componentPath 仍在', () => {
  const sandbox = { console };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    vm.runInContext(fs.readFileSync(path.join(SHIM_DIR, file), 'utf8'), context, { filename: file });
  }
  vm.runInContext(FIXTURE, context, { filename: 'factory-slots.client.js' });
  const out = JSON.parse(applyFixture(context));
  assert.deepEqual(out.publishedKeys, []);
  for (const slot of out.slots) {
    assert.match(slot.componentPath, /^__dshSlots\./);
    assert.equal(slot.published, false);
  }
});
