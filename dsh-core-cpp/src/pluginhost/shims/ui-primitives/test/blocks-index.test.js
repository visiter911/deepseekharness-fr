// SPDX-License-Identifier: Apache-2.0
// test/blocks-index.test.js —— 聚合入口的合并语义与真控件回灌。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');

const SHIM_DIR = path.join(__dirname, '..', '..');
require(path.join(SHIM_DIR, '_internal.js'));
require(path.join(SHIM_DIR, 'jsx-runtime.js'));
const React = require(path.join(SHIM_DIR, 'react.js'));
const Reconciler = require(path.join(SHIM_DIR, 'reconciler.js'));

const PACKAGE = '@deepseek-ai/dsh-client-ui-primitives';
const blocks = require(path.join(__dirname, '..', 'blocks.js'));

/// 先注册一份伪造的 controls shim，再加载聚合入口，模拟「基础控件那一半在」。
function loadIndex(controls) {
  const registry = {};
  global.__dshRegister = (name, factory) => { registry[name] = { factory }; };
  global.__dshRequire = (name) => {
    if (name === PACKAGE + '/blocks') return blocks;
    if (name === PACKAGE + '/controls') {
      if (controls === undefined) throw new Error("cannot find module '" + name + "'");
      return controls;
    }
    throw new Error("cannot find module '" + name + "'");
  };
  // 让 require 缓存失效，每次测试重新执行聚合入口。
  const file = path.join(__dirname, '..', 'blocks-index.js');
  delete require.cache[require.resolve(file)];
  const api = require(file);
  return { api, registry };
}

/// 一个最小的真控件替身，用来验证「真控件优先」。
function FakePill(props) {
  return React.createElement('span', { className: 'RealPill', 'data-real-pill': '' }, props.children);
}

test('聚合入口合并两边导出，controls 优先', () => {
  const { api, registry } = loadIndex({ Pill: FakePill, Button: () => null });
  assert.equal(api.Pill, FakePill, 'controls 的 Pill 覆盖 blocks 的替身');
  assert.equal(typeof api.Button, 'function', 'controls 独有的导出也在');
  assert.equal(typeof api.TerminalBlock, 'function', 'blocks 的导出也在');
  assert.equal(api.__controlsLoaded, true);
  assert.equal(api.__blocksLoaded, true);
  assert.ok(registry[PACKAGE] !== undefined, '注册了主入口');
  assert.ok(registry[PACKAGE + '/client'] !== undefined, '注册了 /client');
});

test('真控件回灌到 blocks 的替身位', () => {
  const { api } = loadIndex({ Pill: FakePill });
  const root = Reconciler.createRoot({});
  root.render(React.createElement(blocks.TerminalBlock, {
    command: 'x', exitCode: 3,
    labels: {
      commandLine: line => 'c' + line, signal: s => s, exitCode: c => 'exit ' + c, noExitCode: 'none',
      running: 'R', failed: 'F', done: 'D', copy: 'C', copied: 'CC', noOutput: 'N',
      collapseAria: 'CA', collapse: 'CO', expandAria: h => 'EA' + h, expand: h => 'E' + h,
    },
  }));
  const seen = [];
  (function walk(node) {
    if (node === null || node === undefined) return;
    if (Array.isArray(node)) { node.forEach(walk); return; }
    if (node.props && node.props['data-real-pill'] === '') seen.push(node);
    for (const child of node.children || []) walk(child);
  })(root.hostTree);
  assert.equal(seen.length, 1, '状态徽标用了真 Pill');
  assert.equal(api.Pill, FakePill);
});

test('基础控件缺失时聚合入口仍可用，退回 blocks 自己的替身', () => {
  const { api } = loadIndex(undefined);
  assert.equal(api.__controlsLoaded, false);
  assert.equal(api.__blocksLoaded, true);
  assert.equal(typeof api.Pill, 'function', '仍有可用 Pill（blocks 替身）');
  assert.equal(api.Pill.name, 'Pill');
});

test('bindControls 忽略非函数覆盖值', () => {
  const table = blocks.bindControls({ Pill: 42, Tag: undefined });
  assert.equal(typeof table.Pill, 'function');
  assert.equal(typeof table.Tag, 'function');
});
