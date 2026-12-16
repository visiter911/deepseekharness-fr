// SPDX-License-Identifier: Apache-2.0
// test/_harness.js —— ui-primitives shim 的 Node 侧装载器。
//
// 装载顺序与 QuickJS 里 install_shims.h 的一致：_internal → jsx-runtime →
// react → reconciler → react-dom → clsx → ui-primitives。装载后同一份全局
// 注册表可用，所以单测拿到的是与宿主里完全相同的模块实例。
'use strict';

const path = require('node:path');

const SHIM_DIR = path.join(__dirname, '..', '..');
const PRIMITIVES_DIR = path.join(__dirname, '..');

/// 按依赖顺序装载全部 shim，返回 { React, Reconciler, JSX, api }。
function loadShims() {
  const internal = require(path.join(SHIM_DIR, '_internal.js'));
  const JSX = require(path.join(SHIM_DIR, 'jsx-runtime.js'));
  const React = require(path.join(SHIM_DIR, 'react.js'));
  const Reconciler = require(path.join(SHIM_DIR, 'reconciler.js'));
  const ReactDOM = require(path.join(SHIM_DIR, 'react-dom.js'));
  const clsx = require(path.join(SHIM_DIR, 'clsx.js'));
  const api = require(path.join(PRIMITIVES_DIR, 'index.js'));
  return { internal, JSX, React, Reconciler, ReactDOM, clsx, api };
}

/// 渲染一个元素并返回宿主树（同步 flush，不依赖微任务）。
function render(React, Reconciler, element) {
  const root = Reconciler.createRoot({ kind: 'test' });
  root.render(element);
  Reconciler.flushSync();
  return root.toHostTree();
}

/// 渲染一个组件（props 形式），返回宿主树。
function renderComponent(React, Reconciler, component, props) {
  return render(React, Reconciler, React.createElement(component, props));
}

/// 把宿主树里的文本节点聚合成一个字符串（便于断言可见文案）。
function textOf(node) {
  if (node === null || node === undefined) return '';
  if (Array.isArray(node)) return node.map(textOf).join('');
  if (typeof node === 'string' || typeof node === 'number') return String(node);
  if (node.type === '#text') return String(node.props && node.props.value !== undefined ? node.props.value : '');
  const children = node.children === undefined ? [] : node.children;
  return children.map(textOf).join('');
}

/// 深度优先找第一个满足条件的节点。
function findNode(node, predicate) {
  if (node === null || node === undefined) return null;
  if (Array.isArray(node)) {
    for (const item of node) {
      const hit = findNode(item, predicate);
      if (hit !== null) return hit;
    }
    return null;
  }
  if (typeof node !== 'object') return null;
  if (node.type === '#text') return null;
  if (predicate(node)) return node;
  const children = node.children === undefined ? [] : node.children;
  for (const child of children) {
    const hit = findNode(child, predicate);
    if (hit !== null) return hit;
  }
  return null;
}

/// 收集所有满足条件的节点。
function findAll(node, predicate, out) {
  const result = out === undefined ? [] : out;
  if (node === null || node === undefined) return result;
  if (Array.isArray(node)) {
    for (const item of node) findAll(item, predicate, result);
    return result;
  }
  if (typeof node !== 'object') return result;
  if (node.type !== '#text' && predicate(node)) result.push(node);
  const children = node.children === undefined ? [] : node.children;
  for (const child of children) findAll(child, predicate, result);
  return result;
}

/// 按 type 找节点。
function byType(node, type) {
  return findAll(node, (item) => item.type === type);
}

/// 一个节点的 className 拆成数组。
function classesOf(node) {
  const raw = node.props === undefined ? undefined : node.props.className;
  if (typeof raw !== 'string') return [];
  return raw.split(/\s+/).filter((name) => name.length > 0);
}

module.exports = {
  SHIM_DIR,
  PRIMITIVES_DIR,
  loadShims,
  render,
  renderComponent,
  textOf,
  findNode,
  findAll,
  byType,
  classesOf,
};
