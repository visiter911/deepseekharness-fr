// SPDX-License-Identifier: Apache-2.0
// test/quickjs-order.test.js —— 模拟 QuickJS 的求值环境：没有 require、没有
// module、没有 process，只有 globalThis 与 loader.js 装的 __dshRegister /
// __dshRequire。按 embed_shims.cmake 里的内嵌顺序求值，断言：
//   1) 每个文件都能在「无 CommonJS」的环境里跑完（不能悄悄依赖 require）；
//   2) 主入口注册的是聚合后的命名空间（后者覆盖前者）；
//   3) 导出完整性在纯注册表路径下同样成立。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..', '..');
const PRIMITIVES_DIR = path.join(__dirname, '..');
const DATA = require(path.join(PRIMITIVES_DIR, 'data.js'));

/// 与 embed_shims.cmake 的 SHIM_FILES 顺序一致。
const ORDER = [
  path.join(SHIM_DIR, 'loader.js'),
  path.join(SHIM_DIR, '_internal.js'),
  path.join(SHIM_DIR, 'jsx-runtime.js'),
  path.join(SHIM_DIR, 'react.js'),
  path.join(SHIM_DIR, 'reconciler.js'),
  path.join(SHIM_DIR, 'react-dom.js'),
  path.join(SHIM_DIR, 'clsx.js'),
  path.join(PRIMITIVES_DIR, 'data.js'),
  path.join(PRIMITIVES_DIR, 'controls.js'),
  path.join(PRIMITIVES_DIR, 'blocks.js'),
  path.join(PRIMITIVES_DIR, 'blocks-index.js'),
  path.join(PRIMITIVES_DIR, 'index.js'),
];

/// 建一个「像 QuickJS 一样干净」的沙箱：只有全局对象 + console。
function createSandbox() {
  const sandbox = { console };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  // QuickJS 的典型全局：没有 module / exports / require / process / Buffer。
  assert.equal(vm.runInContext('typeof module', context), 'undefined');
  assert.equal(vm.runInContext('typeof require', context), 'undefined');
  return context;
}

/// 按顺序求值一个文件（global 脚本语义，与 JS_Eval(JS_EVAL_TYPE_GLOBAL) 一致）。
function evaluate(context, file) {
  const source = fs.readFileSync(file, 'utf8');
  return vm.runInContext(source, context, { filename: path.basename(file) });
}

test('按内嵌顺序在无 CommonJS 的沙箱里求值全部 ui-primitives shim', () => {
  const context = createSandbox();
  for (const file of ORDER) {
    assert.doesNotThrow(() => evaluate(context, file), path.basename(file) + ' 求值失败');
  }
  // loader 提供的全局仍然在。
  assert.equal(vm.runInContext('typeof __dshRegister', context), 'function');
  assert.equal(vm.runInContext('typeof __dshRequire', context), 'function');
});

test('沙箱里主入口拿到的是聚合命名空间（含两半与 327 个导出名）', () => {
  const context = createSandbox();
  for (const file of ORDER) evaluate(context, file);
  vm.runInContext('globalThis.__api = __dshRequire("@deepseek-ai/dsh-client-ui-primitives");', context);
  assert.equal(vm.runInContext('__api.__controlsLoaded', context), true);
  assert.equal(vm.runInContext('__api.__blocksLoaded', context), true);
  assert.equal(vm.runInContext('__api.__placeholderCount', context), 0);
  const names = vm.runInContext('Object.keys(__api).length', context);
  assert.ok(names > 300, '导出数 ' + names);
});

test('沙箱里每个原版导出名都不是 undefined', () => {
  const context = createSandbox();
  for (const file of ORDER) evaluate(context, file);
  vm.runInContext('globalThis.__api = __dshRequire("@deepseek-ai/dsh-client-ui-primitives");', context);
  const missing = DATA.exportNames.filter((name) => vm.runInContext('typeof __api[' + JSON.stringify(name) + ']', context) === 'undefined');
  assert.deepEqual(missing, []);
});

test('沙箱里渲染 Button 产出与原版一致的类名', () => {
  const context = createSandbox();
  for (const file of ORDER) evaluate(context, file);
  const tree = vm.runInContext(`
    (function () {
      var React = __dshRequire('react');
      var Reconciler = __dshRequire('reconciler');
      var api = __dshRequire('@deepseek-ai/dsh-client-ui-primitives');
      var root = Reconciler.createRoot({ kind: 'qjs' });
      root.render(React.createElement(api.Button, { variant: 'primary', size: 'sm' }, 'Go'));
      Reconciler.flushSync();
      return JSON.stringify(root.toHostTree());
    })()
  `, context);
  const host = JSON.parse(tree);
  assert.equal(host.type, 'button');
  assert.equal(host.props.className, 'Button_button Button_primary Button_sm');
  assert.equal(host.children[0].props.value, 'Go');
});

test('沙箱里 CSS module 注册表覆盖全部 module', () => {
  const context = createSandbox();
  for (const file of ORDER) evaluate(context, file);
  const modules = vm.runInContext('Object.keys(__dshCssModules).length', context);
  const sheets = vm.runInContext('Object.keys(__dshCssSheets).length', context);
  assert.ok(modules >= 47, '类名表 ' + modules);
  assert.ok(sheets >= 47, '样式表 ' + sheets);
  const buttonClass = vm.runInContext('__dshCssModules.Button.button', context);
  assert.equal(buttonClass, 'Button_button');
  const sheetHasButton = vm.runInContext('__dshCssSheets.Button.indexOf(".Button_button{") >= 0', context);
  assert.equal(sheetHasButton, true);
});
