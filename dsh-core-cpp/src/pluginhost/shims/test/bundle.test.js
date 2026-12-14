// SPDX-License-Identifier: Apache-2.0
// test/bundle.test.js —— 用**原版真实插件 bundle**（未改一字）验证 shim 兼容性。
//
// 覆盖点：
//   * window.__ModuleLoader__.load（而不是 ESM export）能被接住；
//   * factory(require) 里 require('react') / require('<包>/client') 都能解析；
//   * 经典形式的 React.createElement + 解构 props + useState 条件 return null；
//   * 组件里的 style 对象、aria-* 属性、onClick 回调原样进宿主树；
//   * 卸载（height 变 0 → return null）不崩。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { loadShims } = require('./_harness.js');

const FIXTURE = path.join(__dirname, 'fixtures', 'layout-bottom.client.js');

/// 在一个干净的 vm 上下文里跑 bundle：等价于 QuickJS 的一个新 context。
function loadBundle() {
  const context = vm.createContext({});
  context.globalThis = context;
  // shim 本身在 Node 里已经 require 过（全局挂在 process 上），这里把它们
  // 重新灌进 vm 上下文，模拟宿主每个 context 各装一份。
  const { React, JSX, Reconciler, ReactDOM, internal } = loadShims();
  context.__dshInternal = internal;
  context.__dshReact = React;
  context.__dshJsxRuntime = JSX;
  context.__dshReconciler = Reconciler;
  context.__dshReactDOM = ReactDOM;

  // 用 shim 自己的 loader（同一份源码）在这个上下文里建模块表。
  const loaderSrc = fs.readFileSync(path.join(__dirname, '..', 'loader.js'), 'utf8');
  vm.runInContext(loaderSrc, context, { filename: 'loader.js' });

  // 注册 react 家族的模块（真实宿主里由 embed 的 shim 完成）。
  context.__dshRegister('react', (module) => { module.exports = React; });
  context.__dshRegister('react/jsx-runtime', (module) => { module.exports = JSX; });
  context.__dshRegister('react-dom', (module) => { module.exports = ReactDOM; });
  context.__dshRegister('reconciler', (module) => { module.exports = Reconciler; });

  // 最小 ui-primitives：Button 只是转发 props，验证 require 的包名解析。
  context.__dshRegister('@deepseek-ai/dsh-client-ui-primitives', (module) => {
    const h = React.createElement;
    module.exports = {
      Button: function Button(props) { return h('button', { onClick: props.onClick }, props.children); },
    };
  });

  const source = fs.readFileSync(FIXTURE, 'utf8');
  vm.runInContext(source, context, { filename: 'layout-bottom.client.js' });
  return context;
}

/// 一个最小的 ctx：slots/locale 都是可用的假实现。
function makeCtx() {
  const registered = {};
  return {
    effect(fn) { fn(); },
    locale: { register: (ns, table) => ({ ns, table }) },
    slots: {
      inject(name, fn) { fn(); },
      register(spec, component) { registered[spec.name] = component; return component; },
    },
    registered,
  };
}

test('真实插件 bundle：注册 -> apply -> 渲染', () => {
  const context = loadBundle();
  const plugin = context.__dshLoadPlugin('@fixture/layout-bottom');
  assert.equal(typeof plugin.apply, 'function');
  assert.deepEqual(Array.from(plugin.inject), ['slots', 'locale']);

  const ctx = makeCtx();
  plugin.apply(ctx);
  const Bottom = ctx.registered['shell.bottom'];
  assert.equal(typeof Bottom, 'function');

  const { React, Reconciler } = loadShims();
  const t = (key) => ({ title: 'Bottom content', input: 'Bottom input', grow: 'Grow bottom', collapse: 'Collapse bottom' }[key]);
  const root = Reconciler.createRoot({});
  root.render(React.createElement(Bottom, { t }));

  const tree = root.hostTree;
  assert.equal(tree.type, 'section');
  assert.equal(tree.props['aria-label'], 'Bottom content');
  assert.equal(tree.props['data-bottom-fixture'], '');
  // style 对象来自 vm 上下文（另一个 realm），用 JSON 比较而不是原型比较。
  assert.equal(JSON.stringify(tree.props.style), JSON.stringify({ height: 240, boxSizing: 'border-box', padding: 16 }));
  assert.equal(tree.children.length, 3);
  assert.equal(tree.children[0].type, 'input');
  assert.equal(tree.children[0].props['aria-label'], 'Bottom input');
  assert.equal(tree.children[1].type, 'button');
  assert.equal(tree.children[1].children[0].props.value, 'Grow bottom');
  // onClick 是函数 prop：宿主树里保留函数本体（序列化阶段才转成 __fn）。
  assert.equal(typeof tree.children[1].props.onClick, 'function');
});

test('真实插件 bundle：collapsed（height=0）渲染成 null 不崩', () => {
  const context = loadBundle();
  const plugin = context.__dshLoadPlugin('@fixture/layout-bottom');
  const ctx = makeCtx();
  plugin.apply(ctx);
  const Bottom = ctx.registered['shell.bottom'];
  const { React, Reconciler } = loadShims();

  const root = Reconciler.createRoot({});
  const el = (props) => React.createElement(Bottom, props);
  const t = (k) => k;
  root.render(el({ t }));
  const button = root.hostTree.children[2];
  // 点 "collapse"：height 变 0，组件返回 null
  button.props.onClick();
  Reconciler.flushSync();
  // 单个子节点渲染成 null 时，顶层退化成空 fragment。
  assert.deepEqual(root.hostTree.children, []);
});

test('真实插件 bundle：grow 把 height 改成 360', () => {
  const context = loadBundle();
  const plugin = context.__dshLoadPlugin('@fixture/layout-bottom');
  const ctx = makeCtx();
  plugin.apply(ctx);
  const Bottom = ctx.registered['shell.bottom'];
  const { React, Reconciler } = loadShims();

  const root = Reconciler.createRoot({});
  root.render(React.createElement(Bottom, { t: (k) => k }));
  root.hostTree.children[1].props.onClick();
  Reconciler.flushSync();
  assert.equal(root.hostTree.props.style.height, 360);
});

test('未注册的模块名明确抛错（不是静默 undefined）', () => {
  const context = loadBundle();
  assert.throws(() => context.__dshRequire('zod'), /cannot find module 'zod'/);
});

test('缺少 React 时 bundle 失败信息里带模块名', () => {
  const context = vm.createContext({});
  context.globalThis = context;
  const loaderSrc = fs.readFileSync(path.join(__dirname, '..', 'loader.js'), 'utf8');
  vm.runInContext(loaderSrc, context, { filename: 'loader.js' });
  const source = fs.readFileSync(FIXTURE, 'utf8');
  vm.runInContext(source, context, { filename: 'x.js' });
  // __ModuleLoader__.load 只登记 factory；物化时才 require，所以错误出在这里。
  assert.throws(() => context.__dshLoadPlugin('@fixture/layout-bottom'), /cannot find module 'react'/);
});