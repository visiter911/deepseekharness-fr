// SPDX-License-Identifier: Apache-2.0
// test/_harness.js —— Node 侧装载器：把 shims/*.js 按依赖顺序装进同一份全局，
// 与 QuickJS 里 loader.js 的注册顺序保持一致，这样两侧跑的是同一批文件。
'use strict';

const path = require('node:path');

const SHIM_DIR = path.join(__dirname, '..');

/// 按顺序 require 一批 shim；返回 { React, JSX, Reconciler, ReactDOM, clsx, internal }。
function loadShims() {
  // _internal 必须最先（其余模块第一句就读 global.__dshInternal）。
  const internal = require(path.join(SHIM_DIR, '_internal.js'));
  const JSX = require(path.join(SHIM_DIR, 'jsx-runtime.js'));
  const React = require(path.join(SHIM_DIR, 'react.js'));
  const Reconciler = require(path.join(SHIM_DIR, 'reconciler.js'));
  const ReactDOM = require(path.join(SHIM_DIR, 'react-dom.js'));
  const clsx = require(path.join(SHIM_DIR, 'clsx.js'));
  return { internal, JSX, React, Reconciler, ReactDOM, clsx };
}

/// 建一个 root 并渲染，返回宿主树。
function renderToHost(React, Reconciler, element) {
  const root = Reconciler.createRoot({ kind: 'test-container' });
  root.render(element);
  return root;
}

/// 把宿主树转成便于断言的紧凑形状：
///   {type, props, children} -> {type, props, children}（文本变 type:'#text'）
function compact(node) {
  if (node === null || node === undefined) return null;
  if (Array.isArray(node)) return node.map(compact);
  if (typeof node === 'string' || typeof node === 'number') return { type: '#text', value: String(node) };
  return {
    type: node.type,
    props: node.props || {},
    children: (node.children || []).map(compact),
  };
}

/// 同步跑完所有待处理更新（微任务队列 + reconciler flush）。
async function settle() {
  await Promise.resolve();
  await Promise.resolve();
}

module.exports = { loadShims, renderToHost, compact, settle, SHIM_DIR };
