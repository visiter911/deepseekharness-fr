// SPDX-License-Identifier: Apache-2.0
// test/bundle.test.js —— 用**原版真实插件 bundle**（一字未改）验证兼容性。
//
// 选 ui-file-actions：它只 require 一个模块（本 shim），用到 3 个图标组件，
// 在整棵插件树里依赖面最窄，最适合当「能不能跑」的信号。
// 断言口径：bundle 能注册、能被 __dshLoadPlugin 物化、导出的 apply 是函数、
// 用到的图标组件真的能被渲染出来。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..', '..');
const PRIMITIVES_DIR = path.join(__dirname, '..');
const BUNDLE = path.join(
  __dirname, '..', '..', '..', '..', '..', '..',
  'deepseek-harness', 'packages', 'client',
  'ui-file-actions', 'lib', 'client.js',
);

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
  path.join(PRIMITIVES_DIR, 'index.js'),
];

/// 建一个干净的宿主沙箱并按内嵌顺序求值全部 shim。
function loadHost() {
  const sandbox = { console };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    vm.runInContext(fs.readFileSync(file, 'utf8'), context, { filename: path.basename(file) });
  }
  return context;
}

const missingBundle = fs.existsSync(BUNDLE) ? false : '原版 bundle 不存在：' + BUNDLE;

test('原版 ui-file-actions bundle 能在 shim 环境里注册并物化', { skip: missingBundle }, () => {
  const context = loadHost();
  const source = fs.readFileSync(BUNDLE, 'utf8');
  assert.doesNotThrow(() => {
    vm.runInContext(source, context, { filename: 'ui-file-actions.client.js' });
  }, 'bundle 求值失败');
  const report = vm.runInContext('__dshShimReport()', context);
  assert.ok(report.entries.length > 0, '至少登记了一个插件条目');
  const loaded = vm.runInContext(
    '(function () {' +
    '  var names = __dshShimReport().entries;' +
    '  var id = names.filter(function (name) { return name.indexOf("ui-file-actions") >= 0; })[0];' +
    '  if (id === undefined) return { ok: false, reason: "entry not registered" };' +
    '  var exports = __dshLoadPlugin(id);' +
    '  return { ok: true, keys: Object.keys(exports), applyType: typeof exports.apply };' +
    '})()',
    context,
  );
  assert.equal(loaded.ok, true, loaded.reason);
  assert.equal(loaded.applyType, 'function', '导出的 apply 是函数');
});

test('原版 bundle 用到的图标组件在 shim 里都能渲染', { skip: missingBundle }, () => {
  const context = loadHost();
  const tree = vm.runInContext(
    '(function () {' +
    '  var React = __dshRequire("react");' +
    '  var Reconciler = __dshRequire("reconciler");' +
    '  var api = __dshRequire("@deepseek-ai/dsh-client-ui-primitives");' +
    '  var root = Reconciler.createRoot({ kind: "bundle" });' +
    '  root.render(React.createElement("div", null,' +
    '    React.createElement(api.IconCopyOutlineRegular, { size: 16 }),' +
    '    React.createElement(api.IconDownloadOutlineRegular, { size: 16 }),' +
    '    React.createElement(api.IconSaveOutlineRegular, { size: 16 })));' +
    '  Reconciler.flushSync();' +
    '  return JSON.stringify(root.toHostTree());' +
    '})()',
    context,
  );
  const host = JSON.parse(tree);
  assert.equal(host.children.length, 3);
  assert.equal(host.children[0].props['data-icon'], 'dsw-icon-copy-outline-regular');
  assert.equal(host.children[1].props['data-icon'], 'dsw-icon-download-outline-regular');
  assert.equal(host.children[2].props['data-icon'], 'dsw-icon-save-outline-regular');
});
